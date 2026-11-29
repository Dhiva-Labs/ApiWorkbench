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
/// blocks WebSockets only makes updates slower. After every (re)connect and
/// every `resync` it asks for a catch-up pull, since events may have been
/// missed meanwhile; the change feed's cursor, not the event sequence, is
/// what keeps sync exact.
///
/// It stops by itself when the session ends.
class FeedWatcher {
  /// Creates a watcher. Nothing happens until [start].
  FeedWatcher({
    required Transport transport,
    required Wire wire,
    required SessionManager sessions,
    required this.workspaceId,
    required this.onDocChanged,
    required this.onCatchUp,
    this.minBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    Random? random,
  }) : _transport = transport,
       _wire = wire,
       _sessions = sessions,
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

  /// The first reconnect delay; it doubles on each failure.
  final Duration minBackoff;

  /// The longest reconnect delay, which is also the polling interval while
  /// the socket is down.
  final Duration maxBackoff;

  bool _stopped = true;
  Future<void>? _loop;
  WebSocket? _socket;
  Completer<void>? _nap;
  Timer? _napTimer;
  int? _lastSeq;

  /// Whether the watcher is running.
  bool get isRunning => !_stopped;

  /// Whether the WebSocket is open right now (otherwise it is polling or
  /// waiting to reconnect).
  bool get isLive => _socket != null;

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
      try {
        socket = await _open();
      } on NotSignedInException {
        _stopped = true;
        return;
      } on DhivaCloudException {
        // The token could not be refreshed (offline): poll, back off, retry.
        socket = null;
      }
      if (_stopped) {
        await socket?.close(WebSocketStatus.normalClosure);
        return;
      }
      if (socket != null) {
        final opened = DateTime.now();
        await _listen(socket);
        // A socket that the server closes straight after opening is a
        // failure too, or this would reconnect every second for ever.
        final lasted = DateTime.now().difference(opened);
        failures = lasted > const Duration(seconds: 10) ? 0 : failures + 1;
      } else {
        failures++;
        try {
          await _poll();
        } on NotSignedInException {
          _stopped = true;
          return;
        } on DhivaCloudException {
          // Still offline, or the server is struggling: try again later.
        }
      }
      if (_stopped) return;
      await _sleep(_backoff(failures));
    }
  }

  Future<WebSocket?> _open() async {
    final token = await _sessions.accessToken();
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
      if (identical(_socket, socket)) _socket = null;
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

  /// One poll of `/events?after=`. The first poll only learns the current
  /// position and asks for a catch-up pull.
  Future<void> _poll() async {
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
      return;
    }
    for (final event in response.items) {
      _event(event);
    }
    final seq = body['last_seq'];
    if (seq is int) _lastSeq = seq;
  }

  Duration _backoff(int failures) {
    if (failures <= 0) return minBackoff;
    final exponent = min(failures - 1, 16);
    final raw = minBackoff * pow(2, exponent).toInt();
    final capped = raw > maxBackoff ? maxBackoff : raw;
    // Up to 20% either way, so many clients do not reconnect in step.
    final jitter = 0.8 + _random.nextDouble() * 0.4;
    return capped * jitter;
  }

  Future<void> _sleep(Duration duration) {
    final nap = _nap = Completer<void>();
    _napTimer = Timer(duration, () {
      if (!nap.isCompleted) nap.complete();
    });
    return nap.future;
  }
}
