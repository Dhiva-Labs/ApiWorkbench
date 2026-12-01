import 'dart:async';

import '../api/transport.dart';
import '../auth/auth_state.dart';
import '../auth/session_manager.dart';
import '../errors.dart';
import '../net/wire.dart';
import 'conflict.dart';
import 'document.dart';
import 'feed_watcher.dart';
import 'local_doc_store.dart';
import 'sync_api.dart';
import 'sync_pass.dart';
import 'sync_report.dart';
import 'sync_state_store.dart';

/// Syncs the app's documents of some [kinds] with one workspace.
///
/// [sync] runs once: it pulls the server's changes, then pushes local ones,
/// and returns a [SyncReport]. [start] turns on automatic sync: a pull
/// whenever the workspace's event feed says a document changed, and a sync
/// shortly after the app calls [localChanged]. Only one sync runs at a
/// time; calls that arrive meanwhile are merged into a single follow-up.
///
/// The engine reads the app's documents only through its [LocalDocStore]
/// and uploads only what that store returns. It keeps nothing but a cursor
/// and a revision and hash per document, in the configured
/// `SyncStateStore`. While nobody is signed in, [sync] and [start] throw
/// [NotSignedInException] without touching the network, and [localChanged]
/// does nothing.
///
/// Get one from `DhivaCloud.syncEngine`; use one engine per workspace and
/// store.
class SyncEngine {
  /// Creates the engine. Apps call `DhivaCloud.syncEngine` instead.
  SyncEngine.internal({
    required Transport transport,
    required Wire wire,
    required SessionManager sessions,
    required SyncStateStore state,
    required this.workspaceId,
    required this.store,
    required Set<String> kinds,
    required this.duplicate,
    this.resolver = keepBothResolver,
    this.localChangeDelay = const Duration(seconds: 2),
    this.eventDelay = const Duration(milliseconds: 300),
    this.pollInterval = const Duration(seconds: 30),
    this.pageSize,
  }) : kinds = Set.unmodifiable(kinds),
       _transport = transport,
       _wire = wire,
       _sessions = sessions,
       _state = state,
       _api = SyncApi(transport) {
    if (kinds.isEmpty) {
      throw ArgumentError.value(kinds, 'kinds', 'Name at least one kind.');
    }
    _sessions.addSessionEndHook(_onSessionEnd);
  }

  final Transport _transport;
  final Wire _wire;
  final SessionManager _sessions;
  final SyncStateStore _state;
  final SyncApi _api;

  /// The workspace this engine syncs with.
  final String workspaceId;

  /// The app's documents.
  final LocalDocStore store;

  /// The document kinds this engine syncs; documents of other kinds on the
  /// server are never written to [store].
  final Set<String> kinds;

  /// Decides conflicts; keeps both versions unless the app says otherwise.
  final ConflictResolver resolver;

  /// Makes the copy of a local document that [ConflictResolution.keepBoth]
  /// keeps.
  final DuplicateDoc duplicate;

  /// How long after the last [localChanged] call the sync starts, so a
  /// burst of edits goes up as one.
  final Duration localChangeDelay;

  /// How long after a change event the pull starts, so a burst of events
  /// from one import becomes one pull.
  final Duration eventDelay;

  /// How often the event feed is polled while its WebSocket cannot be
  /// opened, and the longest wait between reconnect attempts.
  final Duration pollInterval;

  /// Change-feed page size; the server's default (200) when null.
  final int? pageSize;

  final _reports = StreamController<SyncReport>.broadcast();
  final _feedChanges = StreamController<void>.broadcast();

  bool _syncing = false;
  Completer<SyncReport>? _current;
  Completer<SyncReport>? _followUp;

  FeedWatcher? _watcher;

  /// The session [_watcher] was started for.
  int? _watcherEpoch;

  /// A `too_many_feeds` wait a stopped watcher had not seen out, and the
  /// session it was for. [start] hands it to the next watcher of the same
  /// session, so stopping and starting again does not ask the server any
  /// sooner; someone else signing in is not held to it.
  ({int epoch, DateTime until})? _feedWait;

  StreamSubscription<AuthState>? _authSub;
  Timer? _localTimer;
  Timer? _eventTimer;
  bool _disposed = false;

  /// The report of every sync, manual or automatic, as it finishes. A sync
  /// that failed has [SyncReport.failure] set.
  Stream<SyncReport> get reports => _reports.stream;

  /// Whether automatic sync is on.
  bool get isWatching => _watcher != null;

  /// Whether the workspace's live feed is open now. While automatic sync is
  /// on and it is not, the engine polls for changes every [pollInterval].
  bool get isLive => _watcher?.isLive ?? false;

  /// When automatic sync will next ask for the live feed, if the server
  /// last answered that this account already has as many open as it allows
  /// (`429 too_many_feeds`); otherwise null. Until then changes arrive by
  /// polling, every [pollInterval]. An app can say so, and that closing
  /// dashboard tabs or other apps that follow a workspace makes room.
  DateTime? get tooManyFeedsUntil => _watcher?.tooManyFeedsUntil;

  /// An event whenever [isLive] or [tooManyFeedsUntil] may have changed,
  /// for a status line that shows how the workspace is followed.
  Stream<void> get feedChanges => _feedChanges.stream;

  /// Whether a sync is running now.
  bool get isSyncing => _syncing;

  /// Pulls, then pushes, and reports what happened.
  ///
  /// If a sync is already running, the returned future completes with the
  /// one that runs after it; any number of calls made meanwhile share that
  /// single follow-up.
  ///
  /// Throws [NotSignedInException] (before any request) when nobody is
  /// signed in, [SessionExpiredException] when the server ended the
  /// session, [NetworkException] when the server cannot be reached,
  /// [LocalStoreException] when the app's store throws, and the other
  /// [ApiException]s for failures that affect every document. Whatever was
  /// settled before the failure stays recorded; nothing is lost or undone,
  /// and the next sync carries on from there.
  Future<SyncReport> sync() {
    if (_disposed) throw StateError('This sync engine has been disposed.');
    if (_syncing) return (_followUp ??= Completer<SyncReport>()).future;
    _syncing = true;
    final first = _current = Completer<SyncReport>();
    unawaited(_drive(first));
    return first.future;
  }

  Future<void> _drive(Completer<SyncReport> first) async {
    var completer = first;
    while (true) {
      try {
        completer.complete(await _runOnce());
      } catch (e, stack) {
        completer.completeError(e, stack);
      }
      // Decided without yielding, so no call can slip in between.
      final next = _followUp;
      if (next == null) {
        _syncing = false;
        _current = null;
        return;
      }
      _followUp = null;
      completer = _current = next;
    }
  }

  Future<SyncReport> _runOnce() async {
    final epoch = await _sessions.requireEpoch();
    final pass = SyncPass(
      api: _api,
      workspaceId: workspaceId,
      kinds: kinds,
      store: store,
      state: _state,
      resolver: resolver,
      duplicate: duplicate,
      checkSession: () => _sessions.checkEpoch(epoch),
      pageSize: pageSize,
    );
    try {
      final report = await pass.run();
      _emit(report);
      return report;
    } on DhivaCloudException catch (e) {
      _emit(pass.report.build(failure: e));
      rethrow;
    } catch (e) {
      _emit(
        pass.report.build(
          failure: DhivaCloudException('Sync failed unexpectedly: $e'),
        ),
      );
      rethrow;
    }
  }

  void _emit(SyncReport report) {
    if (!_reports.isClosed) _reports.add(report);
  }

  /// Turns on automatic sync: follows the workspace's event feed (WebSocket,
  /// with polling when it cannot be opened) and pulls when a document of
  /// these [kinds] changes, and syncs after [localChanged]. Runs one catch-up
  /// sync as soon as the feed connects.
  ///
  /// Throws [NotSignedInException], without opening anything, when nobody
  /// is signed in. Stops by itself when the session ends.
  Future<void> start() async {
    if (_disposed) throw StateError('This sync engine has been disposed.');
    if (_watcher != null) return;
    final epoch = await _sessions.requireEpoch();
    if (_watcher != null) return;
    _authSub = _sessions.states.listen((state) {
      if (state is! SignedIn) unawaited(stop());
    });
    final carried = _feedWait;
    _feedWait = null;
    final wait =
        carried != null &&
            carried.epoch == epoch &&
            carried.until.isAfter(DateTime.now())
        ? carried.until
        : null;
    _watcherEpoch = epoch;
    final watcher = _watcher = FeedWatcher(
      transport: _transport,
      wire: _wire,
      sessions: _sessions,
      workspaceId: workspaceId,
      onDocChanged: _onDocChanged,
      onCatchUp: _onEvent,
      onStateChanged: _feedChanged,
      maxBackoff: pollInterval,
      tooManyFeedsUntil: wait,
    );
    watcher.start();
    if (wait != null) _feedChanged();
  }

  /// Turns automatic sync off. A sync already running finishes.
  Future<void> stop() async {
    _localTimer?.cancel();
    _localTimer = null;
    _eventTimer?.cancel();
    _eventTimer = null;
    final watcher = _watcher;
    _watcher = null;
    if (watcher != null) _keepFeedWait(watcher);
    await _authSub?.cancel();
    _authSub = null;
    await watcher?.stop();
    if (watcher != null) {
      // A refusal that arrived while the watcher was stopping counts too,
      // unless a new watcher has started meanwhile.
      if (_watcher == null) _keepFeedWait(watcher);
      _feedChanged();
    }
  }

  void _keepFeedWait(FeedWatcher watcher) {
    final until = watcher.tooManyFeedsUntil;
    final epoch = _watcherEpoch;
    _feedWait = until == null || epoch == null
        ? null
        : (epoch: epoch, until: until);
  }

  void _feedChanged() {
    if (!_feedChanges.isClosed) _feedChanges.add(null);
  }

  /// Tells the engine the app saved a change to a synced document (or
  /// selected or deleted one). With automatic sync on, a sync starts once
  /// no further call has come for [localChangeDelay]. Otherwise, and while
  /// signed out, it does nothing.
  void localChanged() {
    if (_watcher == null || !_sessions.hasSession) return;
    _localTimer?.cancel();
    _localTimer = Timer(localChangeDelay, _autoSync);
  }

  Future<void> _onDocChanged(Map<String, Object?> payload) async {
    final kind = payload['kind'];
    final id = payload['id'];
    final rev = payload['rev'];
    if (kind is! String || !kinds.contains(kind)) return;
    if (id is String && rev is int) {
      // Our own write coming back needs no pull.
      try {
        final record = (await _state.read(workspaceId)).docs[DocKey(kind, id)];
        if (record != null && rev <= record.rev) return;
      } catch (_) {
        // When in doubt, pull.
      }
    }
    _onEvent();
  }

  void _onEvent() {
    if (_watcher == null) return;
    // The first event starts the clock and later ones ride along, so a
    // steady stream of events still gets pulled regularly.
    _eventTimer ??= Timer(eventDelay, () {
      _eventTimer = null;
      _autoSync();
    });
  }

  Future<void> _autoSync() async {
    if (_watcher == null) return;
    try {
      await sync();
    } on NotSignedInException {
      await stop();
    } catch (_) {
      // Already reported on [reports]; the next trigger tries again.
    }
  }

  Future<void> _onSessionEnd() async {
    await stop();
    final running = _current;
    if (running == null) return;
    try {
      await running.future;
    } catch (_) {
      // It ends with "not signed in"; that is the point.
    }
  }

  /// Stops automatic sync and releases the engine. A sync already running
  /// finishes first.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _sessions.removeSessionEndHook(_onSessionEnd);
    await stop();
    final running = _current;
    if (running != null) {
      try {
        await running.future;
      } catch (_) {
        // Reported already.
      }
    }
    await _reports.close();
    await _feedChanges.close();
  }
}
