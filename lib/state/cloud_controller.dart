import 'dart:async';
import 'dart:io';

import 'package:dhiva_cloud/dhiva_cloud.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../services/cloud/cloud_settings.dart';
import '../services/cloud/keychain_token_store.dart';
import '../services/cloud/rescan_sync_state.dart';
import '../services/secret_fields.dart';
import '../services/secret_store.dart';
import '../services/storage.dart';
import 'app_state.dart';
import 'cloud_doc_store.dart';

/// Makes the cloud client for a server address. Replaced in tests.
typedef CloudClientFactory = Future<DhivaCloud> Function(Uri server);

/// ApiWorkbench's OAuth client id on Dhiva Cloud.
const cloudClientId = 'apiworkbench';

/// The sync engine's sidecar in the data folder: revisions, hashes and a
/// cursor, never content.
const cloudSyncStateFile = 'cloud-sync.json';

/// A conflict met by sync, as the Dhiva Cloud panel lists it.
class CloudConflictNote {
  const CloudConflictNote({required this.at, required this.text});

  final DateTime at;
  final String text;
}

/// Optional Dhiva Cloud sign-in and sync, for Settings > Dhiva Cloud.
///
/// Nothing here reaches the network, or even builds the cloud client,
/// until the person signs in: a fresh install reads `cloud.json` (absent)
/// and stops there. A later start builds the client only when the last
/// sign-in left a session in the keychain. Sync runs only while someone is
/// signed in, a workspace is chosen and at least one item is turned on.
/// Signing out stops it, revokes the session and forgets the tokens and
/// sync state; the person's collections, environments and globals stay as
/// they are.
class CloudController extends ChangeNotifier {
  CloudController(
    this._app,
    this._storage, {
    this.clientFactory,
    this.saveDelay = const Duration(milliseconds: 400),
    this.localChangeDelay = const Duration(seconds: 2),
  });

  final AppState _app;
  final Storage _storage;

  /// Makes the cloud client; the keychain-backed default when null.
  final CloudClientFactory? clientFactory;

  /// Shows the sign-in page; `url_launcher` when null. Replaced in tests,
  /// which play the browser.
  @visibleForTesting
  BrowserOpener? openBrowser;

  /// How long after a local save the synced items are compared again.
  final Duration saveDelay;

  /// The engine's own pause after a local change before it syncs.
  final Duration localChangeDelay;

  CloudSettings settings = CloudSettings();
  Future<void>? _initializing;
  bool _disposed = false;

  DhivaCloud? _cloud;
  StreamSubscription<AuthState>? _authSub;
  SyncEngine? _engine;
  CloudDocStore? _store;
  StreamSubscription<SyncReport>? _reportSub;
  StreamSubscription<SecretDoc>? _savesSub;
  Timer? _saveTimer;
  Map<DocKey, String> _known = {};
  Future<void> _chain = Future.value();
  bool _startingSignIn = false;

  /// What the panel shows.
  List<Workspace>? workspaces;
  bool loadingWorkspaces = false;
  String? workspacesError;
  SyncReport? lastReport;
  DateTime? lastSyncAt;
  bool syncing = false;
  final List<CloudConflictNote> conflicts = [];

  /// The last thing that went wrong, in plain words; cleared by the next
  /// action.
  String? error;

  /// The server ended the session (the app was disconnected from the
  /// dashboard, or it went unused too long). Shown in the panel; sync stays
  /// set up for the next sign-in.
  bool sessionEnded = false;

  /// Whether a cloud client exists. False until the person signs in.
  bool get hasClient => _cloud != null;

  AuthState get authState => _cloud?.auth.state ?? const SignedOut();
  User? get account => _cloud?.auth.account;
  bool get isSignedIn => authState is SignedIn;
  bool get isSigningIn => _startingSignIn || authState is SigningIn;

  /// Whether automatic sync is running.
  bool get isSyncOn => _engine != null;

  /// Why signing in is not possible here, or null. The session must go to
  /// the system keychain, never to the data folder.
  String? get signInBlockedReason {
    if (clientFactory != null) return null;
    final status = _storage.secrets.status;
    if (status.mode == SecretStorageMode.keychain) return null;
    return [
      'Signing in needs the system keychain, so the session is never kept '
          'in a file.',
      ?status.reason,
    ].join(' ');
  }

  /// The workspace sync goes to, when the list has been loaded.
  Workspace? get workspace {
    for (final w in workspaces ?? const <Workspace>[]) {
      if (w.id == settings.workspaceId) return w;
    }
    return null;
  }

  /// Reads `cloud.json` and, if the last sign-in left a session, picks it
  /// up from the keychain (no request) and resumes sync. Called once the
  /// app's data is loaded.
  Future<void> init() => _initializing ??= _init();

  Future<void> _init() async {
    settings = await CloudSettings.load(_storage);
    if (_disposed) return;
    // Local only, unless a sign-in left a session: then sync resumes.
    if (settings.signedIn) await _restore();
    _notify();
  }

  Future<void> _restore() async {
    final url = parseCloudServer(settings.server).url;
    if (url == null) return;
    try {
      final cloud = await _client(url);
      if (await cloud.auth.restore() is! SignedIn) {
        // No session for this server in the keychain: nothing to resume.
        settings.signedIn = false;
        await _saveSettings();
        await _closeClient();
        return;
      }
    } catch (_) {
      // The keychain could not be read; the next start tries again.
      error =
          'The Dhiva Cloud sign-in could not be read from the system '
          'keychain.';
      await _closeClient();
      return;
    }
    await _reconcile();
  }

  Future<DhivaCloud> _client(Uri url) async {
    final existing = _cloud;
    if (existing != null) {
      if ('${existing.config.baseUrl}' == '$url') return existing;
      await _closeClient();
    }
    final cloud = await (clientFactory ?? _defaultClient)(url);
    if (_disposed) {
      await cloud.close();
      throw StateError('The app is closing.');
    }
    _cloud = cloud;
    _authSub = cloud.auth.states.listen(_onAuthState);
    return cloud;
  }

  Future<DhivaCloud> _defaultClient(Uri url) async {
    final dir = await _storage.dataDir();
    return DhivaCloud(
      DhivaCloudConfig(
        baseUrl: url,
        clientId: cloudClientId,
        appName: 'ApiWorkbench',
        deviceName: _deviceName(),
        tokenStore: KeychainTokenStore(_storage.secrets),
        syncStateStore: RescanSyncState(
          FileSyncStateStore(File(p.join(dir.path, cloudSyncStateFile))),
          rescan: (ws) => settings.rescan.contains(ws),
          onRescanned: (ws) async {
            if (settings.rescan.remove(ws)) await _saveSettings();
          },
        ),
      ),
    );
  }

  static String _deviceName() {
    try {
      final host = Platform.localHostname;
      if (host.isNotEmpty && host != 'localhost') return host;
    } catch (_) {}
    return 'ApiWorkbench on ${Platform.operatingSystem}';
  }

  Future<void> _closeClient() async {
    final cloud = _cloud;
    _cloud = null;
    await _authSub?.cancel();
    _authSub = null;
    await cloud?.close();
  }

  void _onAuthState(AuthState state) {
    if (state is SessionExpired) {
      sessionEnded = true;
      workspaces = null;
      unawaited(_serial(_stopEngine));
    }
    _notify();
  }

  // ----------------------------------------------------------- signing in

  /// Opens the browser to sign in, and waits for it to come back.
  Future<void> signIn() async {
    if (isSigningIn || isSignedIn) return;
    error = signInBlockedReason;
    final parsed = parseCloudServer(settings.server);
    error ??= parsed.error;
    if (error != null) {
      _notify();
      return;
    }
    _startingSignIn = true;
    sessionEnded = false;
    _notify();
    try {
      final cloud = await _client(parsed.url!);
      // A session already in the keychain for this server counts.
      if (await cloud.auth.restore() is! SignedIn) {
        await cloud.auth.signIn(openBrowser: openBrowser ?? _launch);
      }
      final user = cloud.auth.account!;
      if (settings.accountId != user.id) {
        // Another account starts with nothing turned on.
        final server = settings.server;
        settings
          ..reset()
          ..server = server
          ..accountId = user.id;
      }
      settings.signedIn = true;
      await _saveSettings();
    } on SignInCancelledException {
      // The person cancelled; nothing to say.
    } on DhivaCloudException catch (e) {
      error = e.message;
    } catch (e) {
      error = 'Signing in failed: $e';
    } finally {
      _startingSignIn = false;
    }
    if (!isSignedIn) {
      // Nothing is kept around while signed out.
      await _closeClient();
      _notify();
      return;
    }
    _notify();
    await loadWorkspaces();
  }

  static Future<void> _launch(Uri url) async {
    if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
      throw const SignInException('The browser could not be opened.');
    }
  }

  /// Stops waiting for the browser.
  Future<void> cancelSignIn() async => _cloud?.auth.cancelSignIn();

  /// Stops sync, revokes the session and forgets the tokens and the sync
  /// state. The collections, environments and globals on this device are
  /// not touched; every sync choice is turned off.
  Future<void> signOut() async {
    error = null;
    await _serial(_stopEngine);
    try {
      var cloud = _cloud;
      if (cloud == null && settings.signedIn) {
        final url = parseCloudServer(settings.server).url;
        if (url != null) cloud = await _client(url);
      }
      await cloud?.auth.signOut();
    } catch (_) {
      error =
          'Signed out, but the session could not be removed from the '
          'system keychain.';
    }
    await _closeClient();
    final server = settings.server;
    settings
      ..reset()
      ..server = server;
    await _saveSettings();
    workspaces = null;
    workspacesError = null;
    lastReport = null;
    lastSyncAt = null;
    conflicts.clear();
    sessionEnded = false;
    _notify();
  }

  /// Sets the server address. Only while signed out. Returns why [text]
  /// is not usable, or null.
  Future<String?> setServer(String text) async {
    if (isSignedIn || isSigningIn) return 'Sign out first.';
    final parsed = parseCloudServer(text);
    if (parsed.error != null) return parsed.error;
    settings.server = '${parsed.url}';
    await _saveSettings();
    await _closeClient();
    _notify();
    return null;
  }

  // ----------------------------------------------------------- workspaces

  /// Loads the workspaces the person can open, and picks one they can
  /// edit when none is chosen. Picking one uploads nothing.
  Future<void> loadWorkspaces() async {
    final cloud = _cloud;
    if (cloud == null || !isSignedIn || loadingWorkspaces) return;
    loadingWorkspaces = true;
    workspacesError = null;
    _notify();
    try {
      final list = await cloud.api.workspaces();
      workspaces = list;
      if (settings.workspaceId == null && list.isNotEmpty) {
        final pick = list.firstWhere(
          (w) => w.canWrite,
          orElse: () => list.first,
        );
        settings
          ..workspaceId = pick.id
          ..workspaceName = pick.name;
        await _saveSettings();
      }
    } on DhivaCloudException catch (e) {
      workspacesError = e.message;
    } finally {
      loadingWorkspaces = false;
      _notify();
    }
    await _reconcile();
  }

  Future<void> chooseWorkspace(Workspace w) async {
    if (w.id == settings.workspaceId) return;
    settings
      ..workspaceId = w.id
      ..workspaceName = w.name;
    await _saveSettings();
    lastReport = null;
    _notify();
    await _reconcile();
  }

  // -------------------------------------------------------------- choices

  Future<void> setCollectionSync(String id, bool on) =>
      _choose(DocKinds.awCollection, id, settings.collections, on);

  Future<void> setEnvironmentSync(String id, bool on) =>
      _choose(DocKinds.awEnvironment, id, settings.environments, on);

  Future<void> setGlobalsSync(bool on) async {
    // Choices are made signed in only: signing in turns nothing on.
    if (!isSignedIn || settings.globals == on) return;
    settings.globals = on;
    final key = DocKey(DocKinds.awGlobals, 'globals').toString();
    on ? settings.stopped.remove(key) : settings.stopped.add(key);
    await _chosen();
  }

  /// Whether items other devices sync to the workspace come here. Turning
  /// it on reads the workspace's changes from the start once, so items
  /// passed over while it was off come in too.
  Future<void> setReceive(bool on) async {
    if (!isSignedIn || settings.receive == on) return;
    settings.receive = on;
    final ws = settings.workspaceId;
    if (on && ws != null) settings.rescan.add(ws);
    await _chosen();
  }

  Future<void> _choose(String kind, String id, Set<String> set, bool on) async {
    if (!isSignedIn) return;
    final key = DocKey(kind, id).toString();
    if (on) {
      if (!set.add(id)) return;
      settings.stopped.remove(key);
    } else {
      if (!set.remove(id)) return;
      settings.stopped.add(key);
    }
    await _chosen();
  }

  Future<void> _chosen() async {
    error = null;
    await _saveSettings();
    _notify();
    final running = _engine;
    await _reconcile();
    // A running engine notices the change once edits pause; a new one
    // catches up as soon as it starts.
    if (running != null && identical(running, _engine)) {
      running.localChanged();
    }
  }

  /// Called by [AppState] when the person deletes a collection. A synced
  /// one is deleted in the cloud too, at the next sync.
  void collectionDeleted(String id) =>
      _deletedHere(DocKinds.awCollection, id, settings.collections);

  /// Called by [AppState] when the person deletes an environment.
  void environmentDeleted(String id) =>
      _deletedHere(DocKinds.awEnvironment, id, settings.environments);

  void _deletedHere(String kind, String id, Set<String> set) {
    if (!set.remove(id)) return;
    settings.deleted.add(DocKey(kind, id).toString());
    unawaited(_saveSettings());
    _notify();
    // A local save follows (the delete itself), which wakes the engine.
  }

  // ----------------------------------------------------------------- sync

  /// Syncs now and waits for it. Errors are shown in the panel.
  Future<void> syncNow() async {
    final engine = _engine;
    if (engine == null) return;
    syncing = true;
    error = null;
    _notify();
    try {
      await engine.sync();
    } on DhivaCloudException catch (e) {
      error = e.message;
    } catch (e) {
      error = 'Sync failed: $e';
    } finally {
      syncing = false;
      _notify();
    }
  }

  bool get _shouldSync =>
      !_disposed &&
      isSignedIn &&
      settings.workspaceId != null &&
      (settings.hasSelection || settings.deleted.isNotEmpty);

  /// Starts or stops the engine to match the choices. Never runs while
  /// signed out or with nothing turned on.
  Future<void> _reconcile() => _serial(() async {
    try {
      await _startOrStop();
    } catch (e) {
      error = 'Sync could not start: $e';
      await _stopEngine();
    }
    _notify();
  });

  Future<void> _startOrStop() async {
    if (!_shouldSync) return _stopEngine();
    final current = _engine;
    if (current != null && current.workspaceId == settings.workspaceId) {
      return;
    }
    await _stopEngine();
    final cloud = _cloud!;
    final store = CloudDocStore(
      app: _app,
      settings: settings,
      saveSettings: _saveSettings,
      onStored: _onStored,
    );
    final engine = cloud.syncEngine(
      workspaceId: settings.workspaceId!,
      store: store,
      kinds: awDocKinds,
      duplicate: store.duplicate,
      resolver: store.resolve,
      localChangeDelay: localChangeDelay,
    );
    _store = store;
    _engine = engine;
    _reportSub = engine.reports.listen(_onReport);
    _known = await _hashes(store);
    _savesSub = _storage.saves.listen((_) => _scheduleCheck());
    try {
      // Catches up once the event feed connects, then follows it.
      await engine.start();
    } on DhivaCloudException catch (e) {
      error = e.message;
      await _stopEngine();
    }
  }

  Future<void> _stopEngine() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    await _savesSub?.cancel();
    _savesSub = null;
    final engine = _engine;
    _engine = null;
    _store = null;
    try {
      await engine?.dispose();
    } catch (_) {
      // It stops with the session either way.
    }
    await _reportSub?.cancel();
    _reportSub = null;
    syncing = false;
  }

  void _onReport(SyncReport r) {
    lastReport = r;
    lastSyncAt = DateTime.now();
    syncing = false;
    final at = DateTime.now();
    for (final c in r.conflicts) {
      conflicts.insert(0, CloudConflictNote(at: at, text: _describe(c)));
    }
    if (conflicts.length > 20) conflicts.removeRange(20, conflicts.length);
    if (r.failure == null && settings.deleted.isNotEmpty) {
      // Every deletion a whole sync did not report as failed is done.
      final failed = {for (final e in r.errors) '${e.key}'};
      final before = settings.deleted.length;
      settings.deleted.removeWhere((k) => !failed.contains(k));
      if (settings.deleted.length != before) {
        unawaited(_saveSettings());
        unawaited(_reconcile());
      }
    }
    _notify();
  }

  String _name(DocKey key) =>
      switch (key.kind) {
        DocKinds.awCollection => _app.collectionById(key.id)?.name,
        DocKinds.awEnvironment => [
          for (final e in _app.environments)
            if (e.id == key.id) e.name,
        ].firstOrNull,
        _ => 'Globals',
      } ??
      key.id;

  String _describe(ResolvedConflict c) {
    final name = _name(c.key);
    if (c.key.kind == DocKinds.awGlobals) {
      return 'The globals changed here and in the cloud. Both sets were '
          'merged; where both had a variable, this device\'s value was kept.';
    }
    final copy = c.copy;
    if (copy != null) {
      return '"$name" changed here and in the cloud. The cloud\'s version '
          'is now "$name"; yours was kept as "${_name(copy)}".';
    }
    return switch (c.reason) {
      ConflictReason.deletedOnServer =>
        '"$name" was deleted in the cloud but changed here, so it was '
            'uploaded again.',
      ConflictReason.deletedLocally =>
        '"$name" was deleted here but changed in the cloud, so it came '
            'back.',
      _ => '"$name" changed here and in the cloud.',
    };
  }

  void _onStored(DocKey key, LocalDoc? doc) {
    if (doc == null) {
      _known.remove(key);
    } else {
      _known[key] = contentHash(doc.content);
    }
  }

  static Future<Map<DocKey, String>> _hashes(CloudDocStore store) async => {
    for (final doc in await store.list()) doc.key: contentHash(doc.content),
  };

  void _scheduleCheck() {
    _saveTimer?.cancel();
    _saveTimer = Timer(saveDelay, () => unawaited(_checkLocal()));
  }

  /// After local saves settle: tells the engine when a synced item's
  /// uploaded form changed. Edits to items that do not sync, and changes
  /// that are never uploaded (current values), cost no request.
  Future<void> _checkLocal() async {
    final engine = _engine;
    final store = _store;
    if (engine == null || store == null) return;
    final Map<DocKey, String> now;
    try {
      now = await _hashes(store);
    } catch (_) {
      // The sync itself reports what cannot be read; just wake it.
      if (identical(engine, _engine)) engine.localChanged();
      return;
    }
    if (mapEquals(now, _known)) return;
    _known = now;
    if (identical(engine, _engine)) engine.localChanged();
  }

  // -------------------------------------------------------------- helpers

  Future<void> _saveSettings() async {
    if (_disposed) return;
    try {
      await settings.save(_storage);
    } catch (_) {
      error = 'The Dhiva Cloud choices could not be saved.';
    }
  }

  Future<void> _serial(Future<void> Function() step) {
    final next = _chain.then((_) => step());
    _chain = next.catchError((_) {});
    return next;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    final engine = _engine;
    _engine = null;
    _store = null;
    unawaited(_savesSub?.cancel());
    unawaited(_authSub?.cancel());
    unawaited(() async {
      try {
        await engine?.dispose();
        await _reportSub?.cancel();
        await _cloud?.close();
      } catch (_) {
        // The app is closing; the session stays stored.
      }
    }());
    super.dispose();
  }
}
