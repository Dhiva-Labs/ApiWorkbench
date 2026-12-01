import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../api/transport.dart';
import '../auth/session_manager.dart';
import '../errors.dart';
import '../net/wire.dart';

/// Follows a workspace's event feed and says when to pull.
///
/// Holds the WebSocket (`/events/stream`) open, reconnecting with
/// exponential back-off and jitter. While the socket cannot be opened it
/// polls `/events?after=` at the back-off cadence instead, so a proxy that
/// blocks WebSockets only makes updates slower; when the server says it
/// stopped at its scan limit with more waiting, it reads again at once, up
/// to [pagesPerWake] reads. After every (re)connect and every `resync` it
/// asks for a catch-up pull, since events may have been missed meanwhile;
/// the change feed's cursor, not the event sequence, is what keeps sync
/// exact.
///
/// The server checks the feed's credential again while it is open and
/// closes the feed with 1008 when the check fails, as it does soon after
/// every access-token renewal. The next connection then uses a token the
/// server has not refused: the session's current one, renewed first if it
/// is still the refused one.
///
/// The server caps how many feeds one account may hold open and refuses
/// the upgrade past it with `429 too_many_feeds`. A place frees up only
/// when one of the person's other tabs or apps lets its feed go, which
/// asking every few seconds would not hurry, so the watcher then leaves
/// the socket alone for [tooManyFeedsWait] and polls meanwhile; see
/// [tooManyFeedsUntil]. Any other `429` is asked again no sooner than its
/// `Retry-After`, up to [longestRetryAfter].
///
/// It stops by itself when the session ends.
class FeedWatcher {
  /// Creates a watcher. Nothing happens until [start]. `tooManyFeedsUntil`
  /// carries on a wait that an earlier watcher of the same session was
  /// given, so that stopping and starting again does not ask sooner.
  FeedWatcher({
    required Transport transport,
    required Wire wire,
    required SessionManager sessions,
    required this.workspaceId,
    required this.onDocChanged,
    required this.onCatchUp,
    this.onStateChanged,
    this.minBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    this.tooManyFeedsWait = const Duration(minutes: 5),
    this.longestRetryAfter = const Duration(minutes: 5),
    DateTime? tooManyFeedsUntil,
    Random? random,
  }) : _transport = transport,
       _wire = wire,
       _sessions = sessions,
       _tooManyFeedsUntil = tooManyFeedsUntil,
       _random = random ?? Random();

  final Transport _transport;
  final Wire _wire;
  final SessionManager _sessions;
  final Random _random;

  /// The workspace whose feed is followed.
  final String workspaceId;

  /// Called with the payload of each `sync.doc.changed` event.
  final void Function(Map<String, Object?> payload) onDocChanged;

  /// Called when events may have been missed and a pull should run.
  final void Function() onCatchUp;

  /// Called whenever [isLive] or [tooManyFeedsUntil] changes.
  final void Function()? onStateChanged;

  /// The first reconnect delay; it doubles on each failure.
  final Duration minBackoff;

  /// The longest reconnect delay, which is also the polling interval while
  /// the socket is down.
  final Duration maxBackoff;

  /// How long the socket is left alone after `429 too_many_feeds`, a fifth
  /// either way so that the apps of one person do not all ask again at the
  /// same moment.
  final Duration tooManyFeedsWait;

  /// The longest one `Retry-After` makes the watcher wait. The server's
  /// rate limits count by the minute; a far longer answer, from a proxy or
  /// whatever else stands in between, would otherwise stop updates for as
  /// long as it says.
  final Duration longestRetryAfter;

  /// Reads of `/events?after=` one poll makes at most while the server
  /// says more are waiting, so a long backlog is read promptly but one
  /// wake never runs on without a pause.
  static const pagesPerWake = 20;

  /// Longer than the server's heartbeat (30 seconds by default) many times
  /// over: a feed refused after this long was not refused for the token it
  /// had just been given.
  static const _lastingFeed = Duration(minutes: 5);

  /// The code of the server's answer to a feed asked for past its cap.
  static const _tooManyFeeds = 'too_many_feeds';

  bool _stopped = true;
  Future<void>? _loop;
  WebSocket? _socket;
  Completer<void>? _nap;
  Timer? _napTimer;
  int? _lastSeq;
  DateTime? _tooManyFeedsUntil;

  /// The token the socket was last opened with.
  String? _openedWith;

  /// A token the server closed the feed over (1008), not yet replaced.
  String? _refused;

  /// The token that replaced a refused one, until a feed with it lasts.
  /// If the server refuses that one too, the trouble is not the token, and
  /// renewing at every attempt would only rotate the session for nothing.
  String? _renewed;

  /// Whether the watcher is running.
  bool get isRunning => !_stopped;

  /// Whether the WebSocket is open right now (otherwise it is polling or
  /// waiting to reconnect).
  bool get isLive => _socket != null;

  /// When the watcher will next ask for the WebSocket, if the server last
  /// answered that the account already has as many live feeds open as it
  /// allows; otherwise null. Until then it polls every [maxBackoff], so
  /// changes still arrive, only later. Closing dashboard tabs or other
  /// apps that follow a workspace makes room.
  DateTime? get tooManyFeedsUntil => _tooManyFeedsUntil;

  /// Starts following the feed. Returns at once; the connection is made in
  /// the background.
  void start() {
    if (!_stopped) return;
    _stopped = false;
    _loop = _run();
  }

  /// Stops following the feed and closes the socket.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _napTimer?.cancel();
    final nap = _nap;
    if (nap != null && !nap.isCompleted) nap.complete();
    final socket = _socket;
    _socket = null;
    await socket?.close(WebSocketStatus.normalClosure);
    await _loop;
  }

  Future<void> _run() async {
    var failures = 0;
    while (!_stopped) {
      WebSocket? socket;
      // What the server asked for: at least this long before the next try.
      var pause = Duration.zero;
      final roomAt = _tooManyFeedsUntil;
      if (roomAt == null || !DateTime.now().isBefore(roomAt)) {
        DateTime? full;
        try {
          socket = await _open();
        } on NotSignedInException {
          _stopped = true;
          return;
        } on RateLimitedException catch (e) {
          if (e.code == _tooManyFeeds) {
            full = DateTime.now().add(_jitter(tooManyFeedsWait));
          } else {
            pause = _bounded(e.retryAfter);
          }
        } on DhivaCloudException {
          // The token could not be refreshed (offline): poll, back off, retry.
          socket = null;
        }
        _setTooManyFeedsUntil(full);
      }
      if (_stopped) {
        await socket?.close(WebSocketStatus.normalClosure);
        return;
      }
      if (socket != null) {
        final used = _openedWith;
        final opened = DateTime.now();
        await _listen(socket);
        final lasted = DateTime.now().difference(opened);
        if (socket.closeCode == WebSocketStatus.policyViolation) {
          _refused = used;
          // Refused after a long while, the token has aged or been
          // replaced since, even if it was a renewed one.
          if (lasted > _lastingFeed) _renewed = null;
        }
        // A socket that the server closes straight after opening is a
        // failure too, or this would reconnect every second for ever.
        failures = lasted > const Duration(seconds: 10) ? 0 : failures + 1;
      } else {
        failures++;
        try {
          await _poll();
        } on NotSignedInException {
          _stopped = true;
          return;
        } on RateLimitedException catch (e) {
          final asked = _bounded(e.retryAfter);
          if (asked > pause) pause = asked;
        } on DhivaCloudException {
          // Still offline, or the server is struggling: try again later.
        }
      }
      if (_stopped) return;
      var wait = _backoff(failures);
      final until = _tooManyFeedsUntil;
      if (until != null) {
        // Ask for the socket again as soon as the wait is over, not at the
        // next poll after it.
        final left = until.difference(DateTime.now());
        if (left < wait) wait = left.isNegative ? Duration.zero : left;
      }
      await _sleep(wait > pause ? wait : pause);
    }
  }

  void _setTooManyFeedsUntil(DateTime? until) {
    if (until == _tooManyFeedsUntil) return;
    _tooManyFeedsUntil = until;
    onStateChanged?.call();
  }

  Future<WebSocket?> _open() async {
    final refused = _refused;
    final renew = refused != null && refused != _renewed;
    // Renewing shares any renewal already in flight, and uses another
    // request's if one has replaced the refused token meanwhile.
    final token = renew
        ? await _sessions.accessTokenAfterRejection(refused)
        : await _sessions.accessToken();
    if (renew) _renewed = token;
    _refused = null;
    _openedWith = token;
    final base = _transport.config.endpoint(
      '/v1/workspaces/${Uri.encodeComponent(workspaceId)}/events/stream',
    );
    final url = base.replace(scheme: base.scheme == 'https' ? 'wss' : 'ws');
    try {
      return await _wire.openWebSocket(url, {'authorization': 'Bearer $token'});
    } on NetworkException {
      return null;
    }
  }

  Future<void> _listen(WebSocket socket) async {
    _socket = socket;
    onStateChanged?.call();
    // The server pings every 30 seconds; this notices a dead link.
    socket.pingInterval = const Duration(seconds: 60);
    try {
      await for (final message in socket) {
        if (_stopped) break;
        if (message is String) _handle(message);
      }
    } catch (_) {
      // A broken connection ends the same way as a closed one.
    } finally {
      if (identical(_socket, socket)) {
        _socket = null;
        onStateChanged?.call();
      }
    }
  }

  void _handle(String text) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      return;
    }
    if (json is! Map<String, Object?>) return;
    switch (json['type']) {
      case 'hello' || 'resync':
        final seq = json['last_seq'];
        if (seq is int) _lastSeq = seq;
        onCatchUp();
      case 'event':
        final event = json['event'];
        if (event is Map<String, Object?>) _event(event);
    }
  }

  void _event(Map<String, Object?> event) {
    final seq = event['seq'];
    if (seq is int) _lastSeq = seq;
    final payload = event['payload'];
    if (event['kind'] == 'sync.doc.changed' &&
        payload is Map<String, Object?>) {
      onDocChanged(payload);
    }
  }

  /// One poll: reads of `/events?after=` until the server has nothing more
  /// waiting, at most [pagesPerWake] of them. The first poll only learns
  /// the current position and asks for a catch-up pull.
  Future<void> _poll() async {
    for (var page = 0; page < pagesPerWake && !_stopped; page++) {
      if (!await _read()) return;
    }
  }

  /// One read of `/events?after=`; true when the server stopped at its
  /// scan limit and more events may already be waiting.
  Future<bool> _read() async {
    final after = _lastSeq;
    final response = await _transport.send(
      'GET',
      '/v1/workspaces/${Uri.encodeComponent(workspaceId)}/events',
      query: {if (after != null) 'after': '$after'},
    );
    final body = response.object;
    if (after == null) {
      final seq = body['last_seq'];
      if (seq is int) _lastSeq = seq;
      onCatchUp();
      return false;
    }
    for (final event in response.items) {
      _event(event);
    }
    final seq = body['last_seq'];
    if (seq is int) _lastSeq = seq;
    return body['more'] == true;
  }

  Duration _bounded(Duration retryAfter) =>
      retryAfter > longestRetryAfter ? longestRetryAfter : retryAfter;

  Duration _backoff(int failures) {
    if (failures <= 0) return minBackoff;
    final exponent = min(failures - 1, 16);
    final raw = minBackoff * pow(2, exponent).toInt();
    return _jitter(raw > maxBackoff ? maxBackoff : raw);
  }

  /// [duration], up to 20% either way, so many clients do not reconnect in
  /// step.
  Duration _jitter(Duration duration) =>
      duration * (0.8 + _random.nextDouble() * 0.4);

  Future<void> _sleep(Duration duration) {
    final nap = _nap = Completer<void>();
    _napTimer = Timer(duration, () {
      if (!nap.isCompleted) nap.complete();
    });
    return nap.future;
  }
}
