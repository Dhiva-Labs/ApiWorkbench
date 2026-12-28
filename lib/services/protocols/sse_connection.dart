import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../models/models.dart';
import '../redirect_policy.dart';
import '../request_builder.dart';
import 'live_connection.dart';

/// Redirects an SSE connection follows before giving up, as dart:io did.
const maxSseRedirects = 5;

/// The shortest wait before a reconnect, whatever the server's `retry:` or
/// the request's setting says. Without it `retry: 0` reconnects in a tight
/// loop.
const minSseRetry = Duration(seconds: 1);

/// The longest line of a stream, in characters. A body that never breaks
/// into lines (a large download, say) would otherwise be buffered whole.
const maxSseLineLength = 1024 * 1024;

/// The most `data` one event may carry, in characters.
const maxSseEventLength = 8 * 1024 * 1024;

/// One event of a `text/event-stream`.
class SseEvent {
  SseEvent({required this.data, this.event = 'message', this.id, this.retry});

  /// The `data` lines joined with newlines.
  final String data;

  /// The `event` field; `message` when the stream did not name one.
  final String event;

  /// The `id` field, when this event carried one.
  final String? id;

  /// The `retry` field (milliseconds), when this event carried one.
  final int? retry;

  @override
  String toString() => 'SseEvent($event, id: $id, retry: $retry, data: $data)';
}

/// Incremental parser for the `text/event-stream` format. Feed it text as it
/// arrives, in chunks of any size; it splits lines on CRLF, LF or CR and
/// returns the events completed by each chunk.
///
/// A line longer than [maxLine] or an event with more data than [maxEvent]
/// stops the parser: see [failure].
class SseParser {
  SseParser({
    this.onComment,
    this.onRetry,
    this.maxLine = maxSseLineLength,
    this.maxEvent = maxSseEventLength,
  });

  /// Called for each `:` comment line (often a keep-alive).
  final void Function(String comment)? onComment;

  /// Called when the server sets the reconnection time with `retry:`.
  final void Function(Duration retry)? onRetry;

  /// Characters one line may have.
  final int maxLine;

  /// Characters of `data` one event may have, counting the newlines that
  /// join its lines.
  final int maxEvent;

  /// Why parsing stopped, once a line or an event grew past its limit; null
  /// while the stream is fine. After that [add] takes nothing more in.
  String? failure;

  final StringBuffer _line = StringBuffer();
  bool _pendingCr = false;
  bool _first = true;

  final List<String> _data = [];
  int _dataLength = 0;
  String? _event;
  String? _id;
  int? _retry;

  /// The id of the last event that carried one, for `Last-Event-ID`.
  String? lastEventId;

  /// Parses [chunk] and returns the events it completed.
  List<SseEvent> add(String chunk) {
    var text = chunk;
    if (_first && text.isNotEmpty) {
      _first = false;
      if (text.codeUnitAt(0) == 0xFEFF) text = text.substring(1);
    }
    final out = <SseEvent>[];
    for (var i = 0; i < text.length && failure == null; i++) {
      final c = text[i];
      if (_pendingCr) {
        _pendingCr = false;
        if (c == '\n') continue; // the LF of a CRLF pair
      }
      if (c == '\n' || c == '\r') {
        _pendingCr = c == '\r';
        final event = _endLine(_line.toString());
        _line.clear();
        if (event != null) out.add(event);
      } else if (_line.length >= maxLine) {
        _fail('The stream sent a line longer than $maxLine characters.');
      } else {
        _line.write(c);
      }
    }
    return out;
  }

  /// Stops parsing and lets go of what was buffered.
  void _fail(String why) {
    failure = why;
    _line.clear();
    _data.clear();
    _dataLength = 0;
  }

  SseEvent? _endLine(String line) {
    if (line.isEmpty) return _dispatch();
    if (line.startsWith(':')) {
      onComment?.call(line.substring(1).trimLeft());
      return null;
    }
    final colon = line.indexOf(':');
    final String field;
    var value = '';
    if (colon < 0) {
      field = line;
    } else {
      field = line.substring(0, colon);
      value = line.substring(colon + 1);
      if (value.startsWith(' ')) value = value.substring(1);
    }
    switch (field) {
      case 'data':
        _dataLength += value.length + 1;
        if (_dataLength > maxEvent) {
          _fail('The stream sent an event longer than $maxEvent characters.');
          return null;
        }
        _data.add(value);
      case 'event':
        _event = value;
      case 'id':
        if (!value.contains('\u0000')) {
          _id = value;
          lastEventId = value;
        }
      case 'retry':
        if (RegExp(r'^\d+$').hasMatch(value)) {
          _retry = int.parse(value);
          onRetry?.call(Duration(milliseconds: _retry!));
        }
    }
    return null;
  }

  SseEvent? _dispatch() {
    SseEvent? event;
    if (_data.isNotEmpty) {
      event = SseEvent(
        data: _data.join('\n'),
        event: (_event == null || _event!.isEmpty) ? 'message' : _event!,
        id: _id,
        retry: _retry,
      );
    }
    _data.clear();
    _dataLength = 0;
    _event = null;
    _id = null;
    _retry = null;
    return event;
  }
}

/// What an SSE request keeps in [RequestModel.protocolConfig].
class SseSettings {
  SseSettings({
    this.autoReconnect,
    this.defaultRetryMs = 3000,
    this.maxReconnects = 0,
    this.showComments = false,
  });

  /// Reconnect when the stream ends or fails. Null until the user chooses;
  /// [reconnectsFor] then decides by the request method.
  bool? autoReconnect;

  /// Whether a request sent with [method] reconnects: the user's choice, or
  /// without one only a GET. Reconnecting sends the request again, and a
  /// POST repeats what it did the first time (a chat completion is billed
  /// again), so that has to be asked for.
  bool reconnectsFor(String method) =>
      autoReconnect ?? method.toUpperCase() == 'GET';

  /// Wait before reconnecting when the server has not set `retry:`. Waits
  /// shorter than [minSseRetry] are raised to it.
  int defaultRetryMs;

  /// Reconnects in a row before giving up; 0 means keep trying. The count
  /// starts again once a connection delivers an event.
  int maxReconnects;

  /// Log `:` comment lines such as keep-alives.
  bool showComments;

  /// `reconnect` is written only once the user has chosen, so that a
  /// request saved without a choice keeps following its method.
  Map<String, dynamic> toJson() => {
    'reconnect': ?autoReconnect,
    'defaultRetryMs': defaultRetryMs,
    'maxReconnects': maxReconnects,
    'showComments': showComments,
  };

  factory SseSettings.fromJson(Map<String, dynamic> j) {
    // Earlier versions saved `autoReconnect` with every other setting, and
    // it was on unless switched off. A saved `true` there is therefore not
    // a choice (changing the retry time wrote it too); only `false` is.
    final choice = j['reconnect'];
    return SseSettings(
      autoReconnect: choice is bool
          ? choice
          : (j['autoReconnect'] == false ? false : null),
      defaultRetryMs: jsonInt(j['defaultRetryMs'], 3000).clamp(0, 3600000),
      maxReconnects: jsonInt(j['maxReconnects'], 0).clamp(0, 1000),
      showComments: jsonBool(j['showComments'], false),
    );
  }
}

/// Everything an SSE connection needs, with variables already filled in.
class SseConfig {
  SseConfig({
    required this.url,
    this.method = 'GET',
    this.headers = const [],
    this.body = '',
    bool? autoReconnect,
    this.defaultRetry = const Duration(seconds: 3),
    this.maxReconnects = 0,
    this.showComments = false,
    this.connectTimeout = const Duration(seconds: 30),
    this.clientFactory,
  }) : autoReconnect = autoReconnect ?? method.toUpperCase() == 'GET';

  final Uri url;

  /// `GET`, or `POST` for APIs that stream a reply to a request body.
  final String method;
  final List<MapEntry<String, String>> headers;
  final String body;

  /// Reconnect when the stream ends or fails. Left out, only a GET does:
  /// see [SseSettings.reconnectsFor].
  final bool autoReconnect;
  final Duration defaultRetry;
  final int maxReconnects;
  final bool showComments;
  final Duration connectTimeout;
  final ClientFactory? clientFactory;

  /// The config for request [r]. Throws `RequestBuildException` when the
  /// URL is unusable.
  factory SseConfig.fromRequest(
    RequestModel r,
    Map<String, String> vars, {
    ClientFactory? clientFactory,
  }) {
    final s = SseSettings.fromJson(r.protocolConfig);
    final method = r.method.toUpperCase() == 'POST' ? 'POST' : 'GET';
    return SseConfig(
      url: resolveUrl(
        r,
        vars,
        plain: 'http',
        secure: 'https',
        allowed: const {'http', 'https'},
        what: 'Server-Sent Events',
      ),
      method: method,
      headers: resolveHeaders(r, vars),
      body: method == 'POST' ? substituteVars(r.body, vars) : '',
      autoReconnect: s.reconnectsFor(method),
      defaultRetry: Duration(milliseconds: s.defaultRetryMs),
      maxReconnects: s.maxReconnects,
      showComments: s.showComments,
      clientFactory: clientFactory,
    );
  }
}

/// A live `text/event-stream` connection that reconnects with
/// `Last-Event-ID`.
class SseConnection extends LiveConnection {
  SseConnection({super.logCapacity});

  HttpClient? _client;
  StreamSubscription<String>? _sub;
  Timer? _retryTimer;
  SseConfig? _config;
  bool _wanted = false;
  int _generation = 0;
  int _reconnects = 0;
  Duration? _serverRetry;

  /// The id of the last event received; sent as `Last-Event-ID` on reconnect.
  String? lastEventId;

  /// HTTP status of the latest response.
  int? statusCode;

  /// How long the next reconnect will wait: what the server asked for with
  /// `retry:`, else the request's setting, and never less than
  /// [minSseRetry].
  Duration get retry {
    final asked =
        _serverRetry ?? _config?.defaultRetry ?? const Duration(seconds: 3);
    return asked < minSseRetry ? minSseRetry : asked;
  }

  /// Starts streaming. Completes when the first response has started or
  /// failed; the stream itself keeps running.
  Future<void> start(SseConfig config) async {
    if (isClosed || state != LinkState.idle) return;
    _config = config;
    _wanted = true;
    _reconnects = 0;
    _serverRetry = null;
    lastEventId = null; // a fresh start; only reconnects resume
    await _open();
  }

  Future<void> _open() async {
    final config = _config!;
    final gen = ++_generation;
    final reconnecting = _reconnects > 0;
    setLinkState(
      reconnecting ? LinkState.reconnecting : LinkState.connecting,
      detail: reconnecting ? 'attempt $_reconnects' : '',
    );
    note(
      '${reconnecting ? 'Reconnecting' : 'Connecting'}: '
      '${config.method} ${config.url}',
      meta: {'Last-Event-ID': ?lastEventId},
    );
    final client = config.clientFactory?.call() ?? HttpClient();
    client.connectionTimeout = config.connectTimeout;
    _client = client;
    try {
      final response = await _send(client, config, gen);
      if (response == null) return; // stopped or replaced meanwhile
      if (gen != _generation || !_wanted || isClosed) {
        client.close(force: true);
        return;
      }
      statusCode = response.statusCode;
      final type = response.headers.contentType;
      if (response.statusCode != 200) {
        final detail = await _readSnippet(response);
        // Reading the body took a moment: Stop, or Stop and Start again,
        // may have happened meanwhile, and this attempt must not end the
        // connection that replaced it.
        if (gen != _generation || isClosed) {
          client.close(force: true);
          return;
        }
        note(
          'The server answered ${response.statusCode} '
          '${response.reasonPhrase}${detail.isEmpty ? '' : '\n$detail'}',
          error: true,
        );
        client.close(force: true);
        _client = null;
        // Per the SSE spec a non-200 answer is a failure, not a lost stream.
        _wanted = false;
        setLinkState(LinkState.idle);
        return;
      }
      setLinkState(LinkState.connected);
      note(
        'Connected, streaming',
        meta: {
          'status': '${response.statusCode}',
          if (type != null) 'content-type': type.mimeType,
        },
      );
      if (type != null && type.mimeType != 'text/event-stream') {
        note(
          'The response is ${type.mimeType}, not text/event-stream. '
          'Events are parsed anyway.',
          error: true,
        );
      }
      final parser = SseParser(
        onComment: (c) {
          if (config.showComments) {
            log.add(Direction.received, label: 'comment', text: c);
          }
        },
        onRetry: (d) {
          _serverRetry = d;
        },
      )..lastEventId = lastEventId;
      _sub = response
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen(
            (chunk) {
              for (final e in parser.add(chunk)) {
                _onEvent(e);
              }
              lastEventId = parser.lastEventId ?? lastEventId;
              final failure = parser.failure;
              if (failure != null) {
                // Trying again would only fetch the same oversized body.
                note('$failure The stream was closed.', error: true);
                _wanted = false;
                _ended(gen);
              }
            },
            onError: (Object e) {
              if (gen != _generation) return;
              note('Stream error: ${describeError(e)}', error: true);
              _ended(gen);
            },
            onDone: () {
              if (gen != _generation) return;
              note('The server ended the stream');
              _ended(gen);
            },
            cancelOnError: true,
          );
    } catch (e) {
      client.close(force: true);
      if (gen != _generation || isClosed) return;
      _client = null;
      note('Could not connect: ${describeError(e)}', error: true);
      _ended(gen);
    }
  }

  /// Opens the stream, following redirects here rather than in dart:io so
  /// that a hop to another origin goes without credentials (the same rules
  /// as the HTTP service, see [RedirectCredentialPolicy]). A `Location`
  /// that is not http(s) or has no host is not followed; that response is
  /// returned and reported like any other non-200 answer. Null when the
  /// connection was stopped or replaced while redirecting.
  Future<HttpClientResponse?> _send(
    HttpClient client,
    SseConfig config,
    int gen,
  ) async {
    const policy = RedirectCredentialPolicy();
    var url = config.url;
    var method = config.method;
    var headers = config.headers;
    var body = config.body;
    for (var hops = 0; ; hops++) {
      final request = await client.openUrl(method, url);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      for (final h in headers) {
        request.headers.set(h.key, h.value, preserveHeaderCase: true);
      }
      final lastId = lastEventId;
      if (lastId != null && lastId.isNotEmpty) {
        request.headers.set('Last-Event-ID', lastId);
      }
      if (method == 'POST' && body.isNotEmpty) {
        if (request.headers.value(HttpHeaders.contentTypeHeader) == null) {
          request.headers.set(
            HttpHeaders.contentTypeHeader,
            _isJson(body) ? 'application/json' : 'text/plain; charset=utf-8',
          );
        }
        request.add(utf8.encode(body));
      }
      final response = await request.close();
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (!redirectStatusCodes.contains(response.statusCode) ||
          location == null) {
        return response;
      }
      final target = redirectTarget(url, location);
      if (target == null) {
        note(
          'Not following the redirect to "$location": only http(s) '
          'addresses with a host are followed.',
          error: true,
        );
        return response;
      }
      if (hops >= maxSseRedirects) {
        note('Stopped after $maxSseRedirects redirects.', error: true);
        return response;
      }
      await response.drain<void>().catchError((_) {});
      if (gen != _generation || !_wanted || isClosed) {
        client.close(force: true);
        return null;
      }
      note('Redirected (${response.statusCode}) to $target');
      headers = policy.filter(headers, from: url, to: target);
      final m = redirectMethod(method, response.statusCode);
      if (!m.keepBody) {
        method = m.method;
        body = '';
        headers = [
          for (final h in headers)
            if (h.key.toLowerCase() != 'content-type' &&
                h.key.toLowerCase() != 'content-length')
              h,
        ];
      }
      url = target;
    }
  }

  Future<String> _readSnippet(HttpClientResponse r) async {
    try {
      final text = await r
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 3));
      final t = text.trim();
      return t.length > 400 ? '${t.substring(0, 400)}…' : t;
    } catch (_) {
      return '';
    }
  }

  void _onEvent(SseEvent e) {
    // Only a stream that delivered something counts as working again. A
    // server that answers 200 and hangs up at once must still run into the
    // reconnect limit.
    _reconnects = 0;
    final meta = <String, String>{
      'id': ?e.id,
      if (e.retry != null) 'retry': '${e.retry} ms',
    };
    log.add(Direction.received, label: e.event, text: e.data, meta: meta);
  }

  /// The stream is over (ended, failed or never started); reconnect or stop.
  void _ended(int gen) {
    _sub?.cancel();
    _sub = null;
    _client?.close(force: true);
    _client = null;
    final config = _config!;
    if (!_wanted || !config.autoReconnect) {
      _wanted = false;
      setLinkState(LinkState.idle);
      return;
    }
    _reconnects++;
    if (config.maxReconnects > 0 && _reconnects > config.maxReconnects) {
      note('Gave up after ${config.maxReconnects} reconnects', error: true);
      _wanted = false;
      setLinkState(LinkState.idle);
      return;
    }
    final wait = retry;
    setLinkState(
      LinkState.reconnecting,
      detail: 'attempt $_reconnects in ${wait.inMilliseconds} ms',
    );
    note('Reconnecting in ${wait.inMilliseconds} ms');
    _retryTimer?.cancel();
    _retryTimer = Timer(wait, () {
      if (_wanted && !isClosed) _open();
    });
  }

  /// Stops the stream and any pending reconnect.
  void stop() {
    if (!_wanted && state == LinkState.idle) return;
    _wanted = false;
    _generation++;
    _retryTimer?.cancel();
    _sub?.cancel();
    _sub = null;
    _client?.close(force: true);
    _client = null;
    note('Stopped');
    setLinkState(LinkState.idle);
  }

  @override
  void close() {
    if (isClosed) return;
    _wanted = false;
    _generation++;
    _retryTimer?.cancel();
    _sub?.cancel();
    _client?.close(force: true);
    markClosed();
  }
}

bool _isJson(String text) {
  try {
    jsonDecode(text);
    return true;
  } on FormatException {
    return false;
  }
}
