/// A small HTTP server that answers with a collection's saved examples.
/// `dart:io` only, no packages and no extra isolate, so that a running mock
/// costs little more than its listening socket:
///
/// - nothing exists until [MockServer.start], and [MockServer.stop] frees
///   it all;
/// - request bodies are counted and thrown away unless an example asks for
///   them, and then at most [MockServerConfig.maxBodyBytes] are kept;
/// - the log is a fixed ring of [MockServerConfig.logSize] small records
///   (no bodies, no headers);
/// - at most [MockServerConfig.maxActive] requests are worked on at once;
///   more get `503`;
/// - idle connections are closed after a few seconds.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../dynamic_vars.dart';
import '../http_reason.dart';
import 'mock_table.dart';

/// How a mock server listens and behaves.
class MockServerConfig {
  const MockServerConfig({
    this.port = defaultPort,
    this.lan = false,
    this.cors = true,
    this.delayMs = 0,
    this.logSize = 200,
    this.maxActive = 64,
    this.maxBodyBytes = 256 * 1024,
    this.maxUploadBytes = 64 * 1024 * 1024,
    this.idleTimeout = const Duration(seconds: 5),
  });

  static const defaultPort = 4010;

  /// The port to listen on; 0 lets the system choose a free one.
  final int port;

  /// False listens on this device only (127.0.0.1 and ::1). True listens
  /// on every network interface, so other devices on the network can reach
  /// the mock.
  final bool lan;

  /// Answer browsers' cross-origin checks so that web pages can call the
  /// mock.
  final bool cors;

  /// Wait this long before every answer.
  final int delayMs;

  /// How many requests the log remembers.
  final int logSize;

  /// How many requests may be in progress at once.
  final int maxActive;

  /// How much of a request body is kept for `{{$body}}` placeholders.
  final int maxBodyBytes;

  /// A request body larger than this is refused with `413`.
  final int maxUploadBytes;

  final Duration idleTimeout;

  /// The longest delay a request may ask for with `x-mock-delay`.
  static const maxDelayMs = 60 * 1000;
}

/// One answered request, as the log keeps it.
class MockHit {
  MockHit({
    required this.at,
    required this.method,
    required this.path,
    required this.status,
    required this.micros,
    required this.bytes,
    this.route,
    this.reply,
  });

  final DateTime at;
  final String method;

  /// Path and query, shortened to [maxPath] characters.
  final String path;
  final int status;

  /// Time taken to answer, in microseconds (including any delay).
  final int micros;

  /// Size of the body sent.
  final int bytes;

  /// The matched route's pattern, or null when nothing matched.
  final String? route;

  /// The example's name, or null.
  final String? reply;

  bool get matched => route != null;

  static const maxPath = 240;
}

/// The last requests a server answered: a ring that never grows.
class MockLog {
  MockLog(int size) : _ring = List<MockHit?>.filled(size < 1 ? 1 : size, null);

  final List<MockHit?> _ring;
  int _next = 0;
  int _count = 0;

  int get length => _count;
  int get capacity => _ring.length;

  void add(MockHit hit) {
    _ring[_next] = hit;
    _next = (_next + 1) % _ring.length;
    if (_count < _ring.length) _count++;
  }

  /// The [i]-th newest record (0 is the latest).
  MockHit operator [](int i) {
    RangeError.checkValidIndex(i, this, 'index', _count);
    return _ring[(_next - 1 - i) % _ring.length]!;
  }

  /// Newest first.
  List<MockHit> toList() => [for (var i = 0; i < _count; i++) this[i]];

  void clear() {
    _ring.fillRange(0, _ring.length, null);
    _next = 0;
    _count = 0;
  }
}

/// A running mock server. Make one with [start].
class MockServer {
  MockServer._(this._servers, this.config, this._table, this._tableSource)
    : log = MockLog(config.logSize);

  final List<HttpServer> _servers;
  final MockServerConfig config;
  final MockTable Function()? _tableSource;
  MockTable _table;

  /// The last requests answered.
  final MockLog log;

  /// Called after each answer (on this isolate).
  void Function(MockHit hit)? onHit;

  /// Requests answered since the start.
  int total = 0;

  /// Of [total], those that matched a route.
  int matched = 0;

  int _active = 0;
  bool _stopped = false;

  /// The port actually bound (differs from the configured one when it was
  /// 0).
  int get port => _servers.first.port;

  bool get running => !_stopped;

  /// The address clients on this device use.
  String get localUrl => 'http://localhost:$port';

  /// The routes being served.
  MockTable get table {
    final source = _tableSource;
    if (source != null) _table = source();
    return _table;
  }

  /// Serves [table] from now on.
  set table(MockTable value) => _table = value;

  /// Starts a server for [table].
  ///
  /// [tableSource], when given, is asked for the table before each request
  /// and should return the same object until the collection changes; it lets
  /// a caller rebuild the table only when a request actually arrives.
  ///
  /// Throws [SocketException] when the port cannot be bound.
  static Future<MockServer> start(
    MockTable table, {
    MockServerConfig config = const MockServerConfig(),
    MockTable Function()? tableSource,
  }) async {
    final servers = <HttpServer>[];
    final v4 = await HttpServer.bind(
      config.lan ? InternetAddress.anyIPv4 : InternetAddress.loopbackIPv4,
      config.port,
    );
    servers.add(v4);
    try {
      // Browsers and curl may resolve "localhost" to ::1 first.
      servers.add(
        await HttpServer.bind(
          config.lan ? InternetAddress.anyIPv6 : InternetAddress.loopbackIPv6,
          v4.port,
          v6Only: true,
        ),
      );
    } on SocketException {
      // No IPv6 here, or the port is taken there: IPv4 is enough.
    }
    final mock = MockServer._(servers, config, table, tableSource);
    for (final s in servers) {
      s
        ..idleTimeout = config.idleTimeout
        ..autoCompress = false
        // An example's own headers are the answer; dart:io's defaults
        // (x-frame-options and friends) are not part of it.
        ..defaultResponseHeaders.clear();
      s.listen(mock._handle, onError: (_) {});
    }
    return mock;
  }

  /// Stops listening and closes every connection.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    onHit = null;
    await Future.wait([for (final s in _servers) s.close(force: true)]);
  }

  Future<void> _handle(HttpRequest req) async {
    final started = Stopwatch()..start();
    final res = req.response;
    var status = 500;
    var sent = 0;
    String? routePattern;
    String? replyName;
    _active++;
    try {
      if (_active > config.maxActive) {
        status = 503;
        sent = _plain(req, 503, 'The mock server is busy.', close: true);
        return;
      }
      final method = req.method.toUpperCase();
      final cors = config.cors;

      if (cors && method == 'OPTIONS' && _isPreflight(req)) {
        await _discard(req);
        status = 204;
        res.statusCode = 204;
        _corsHeaders(req, res, preflight: true);
        res.headers.contentLength = 0;
        return;
      }

      final table = this.table;
      final List<String> segments;
      try {
        segments = req.uri.pathSegments
            .where((s) => s.isNotEmpty)
            .toList(growable: false);
      } catch (_) {
        status = 400;
        sent = _plain(req, 400, 'The request path cannot be decoded.');
        return;
      }
      final match = table.match(method, segments);
      if (match == null) {
        await _discard(req);
        final allowed = table.methodsFor(segments);
        if (cors) _corsHeaders(req, res);
        if (allowed.isNotEmpty) {
          status = 405;
          res.headers.set('allow', allowed.join(', '));
          sent = _json(res, 405, {
            'error': 'No example for ${req.method} on this path.',
            'allowed': allowed,
          });
        } else {
          status = 404;
          sent = _json(res, 404, {
            'error': 'No mock route matches ${req.method} ${req.uri.path}.',
            'hint':
                'Save a response example on a request with this method and '
                'path in "${table.collectionName}".',
          });
        }
        return;
      }
      routePattern = match.route.pattern;

      final wantCode = int.tryParse(
        req.headers.value('x-mock-response-code') ?? '',
      );
      Map<String, String> query;
      try {
        query = req.uri.queryParameters;
      } catch (_) {
        query = const {};
      }
      final reply = table.pick(
        match.route,
        wantId: req.headers.value('x-mock-response-id'),
        wantName: req.headers.value('x-mock-response-name'),
        wantCode: wantCode,
        query: query,
      );

      Uint8List? requestBody;
      if (reply != null && reply.usesBody) {
        requestBody = await _readBody(req);
      } else if (!await _discard(req)) {
        status = 413;
        sent = _plain(req, 413, 'The request body is too large.', close: true);
        return;
      }

      final delay = _delay(req);
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));

      if (cors) _corsHeaders(req, res);
      if (reply == null) {
        if (wantCode != null && wantCode >= 100 && wantCode <= 599) {
          // Any status on demand, for testing error handling without
          // saving an example for each.
          status = wantCode;
          res.statusCode = wantCode;
          res.reasonPhrase = httpReason(wantCode);
          res.headers.contentLength = 0;
          return;
        }
        status = 404;
        sent = _json(res, 404, {
          'error': 'This route has no example with that name or id.',
          'examples': [for (final r in match.route.replies) r.name],
        });
        return;
      }
      replyName = reply.name;
      status = reply.status;
      res.statusCode = reply.status;
      final reason = reply.reason.isNotEmpty
          ? reply.reason
          : httpReason(reply.status);
      if (reason.isNotEmpty) res.reasonPhrase = reason;

      String? Function(String)? lookup;
      if (reply.templated) {
        lookup = _lookup(req, match, table.vars, requestBody);
      }
      final headers = reply.headers;
      var hasType = false;
      for (var i = 0; i < headers.length; i += 2) {
        final name = headers[i];
        if (name.toLowerCase() == 'content-type') hasType = true;
        final value = lookup == null
            ? headers[i + 1]
            : fillPlaceholders(headers[i + 1], lookup);
        try {
          res.headers.add(name, value, preserveHeaderCase: true);
        } catch (_) {
          // A header name or value HTTP cannot carry is left out.
        }
      }
      final Uint8List body = lookup == null
          ? table.staticBody(reply)
          : utf8.encode(fillPlaceholders(reply.body, lookup));
      if (!hasType && body.isNotEmpty) {
        res.headers.set('content-type', _guessType(reply.body));
      }
      final bodiless =
          method == 'HEAD' ||
          reply.status == 204 ||
          reply.status == 304 ||
          reply.status < 200;
      if (bodiless) {
        if (method == 'HEAD') res.headers.contentLength = body.length;
      } else {
        res.headers.contentLength = body.length;
        res.add(body);
        sent = body.length;
      }
    } catch (_) {
      // The client went away, or the answer could not be prepared.
    } finally {
      started.stop();
      // The request is logged before its answer is sent off, so whoever
      // gets the answer finds it in the log already.
      if (!_stopped) {
        total++;
        if (routePattern != null) matched++;
        final uri = req.uri.toString();
        final hit = MockHit(
          at: DateTime.now(),
          method: req.method,
          path: uri.length > MockHit.maxPath
              ? '${uri.substring(0, MockHit.maxPath)}…'
              : uri,
          status: status,
          micros: started.elapsedMicroseconds,
          bytes: sent,
          route: routePattern,
          reply: replyName,
        );
        log.add(hit);
        onHit?.call(hit);
      }
      try {
        await res.close();
      } catch (_) {
        // The client went away, or the answer could not be written.
      } finally {
        _active--;
      }
    }
  }

  int _delay(HttpRequest req) {
    var ms = config.delayMs;
    final asked = int.tryParse(req.headers.value('x-mock-delay') ?? '');
    if (asked != null && asked >= 0) ms = asked;
    return ms > MockServerConfig.maxDelayMs ? MockServerConfig.maxDelayMs : ms;
  }

  /// Reads and drops the request body without keeping it. False when it is
  /// larger than the upload limit.
  Future<bool> _discard(HttpRequest req) async {
    final declared = req.contentLength;
    if (declared == 0) return true;
    if (declared > config.maxUploadBytes) return false;
    var seen = 0;
    await for (final chunk in req) {
      seen += chunk.length;
      if (seen > config.maxUploadBytes) return false;
    }
    return true;
  }

  /// The first [MockServerConfig.maxBodyBytes] of the request body; the rest
  /// is dropped.
  Future<Uint8List> _readBody(HttpRequest req) async {
    final limit = config.maxBodyBytes;
    final out = BytesBuilder(copy: false);
    var seen = 0;
    await for (final chunk in req) {
      seen += chunk.length;
      if (out.length < limit) {
        final room = limit - out.length;
        out.add(chunk.length <= room ? chunk : chunk.sublist(0, room));
      }
      if (seen > config.maxUploadBytes) break;
    }
    return out.takeBytes();
  }

  static bool _isPreflight(HttpRequest req) =>
      req.headers.value('access-control-request-method') != null;

  static void _corsHeaders(
    HttpRequest req,
    HttpResponse res, {
    bool preflight = false,
  }) {
    final h = res.headers;
    final origin = req.headers.value('origin');
    // A named origin (not *) is what browsers need for requests that carry
    // cookies or an Authorization header.
    h.set('access-control-allow-origin', origin ?? '*');
    if (origin != null) {
      h.set('access-control-allow-credentials', 'true');
      h.set('vary', 'Origin');
    }
    if (preflight) {
      h.set(
        'access-control-allow-methods',
        req.headers.value('access-control-request-method') ??
            'GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS',
      );
      final asked = req.headers.value('access-control-request-headers');
      h.set('access-control-allow-headers', asked ?? '*');
      h.set('access-control-max-age', '600');
    } else {
      h.set('access-control-expose-headers', '*');
    }
  }

  /// Writes a plain-text answer; [_handle] sends it off. Returns its size.
  int _plain(HttpRequest req, int status, String text, {bool close = false}) {
    final res = req.response;
    final bytes = utf8.encode(text);
    res.statusCode = status;
    if (close) res.persistentConnection = false;
    res.headers
      ..set('content-type', 'text/plain; charset=utf-8')
      ..contentLength = bytes.length;
    res.add(bytes);
    return bytes.length;
  }

  int _json(HttpResponse res, int status, Object data) {
    final bytes = utf8.encode(jsonEncode(data));
    res.statusCode = status;
    res.headers
      ..set('content-type', 'application/json; charset=utf-8')
      ..contentLength = bytes.length;
    res.add(bytes);
    return bytes.length;
  }

  static String _guessType(String body) {
    final t = body.trimLeft();
    if (t.startsWith('{') || t.startsWith('[')) {
      return 'application/json; charset=utf-8';
    }
    if (t.startsWith('<?xml')) return 'application/xml; charset=utf-8';
    if (t.startsWith('<')) return 'text/html; charset=utf-8';
    return 'text/plain; charset=utf-8';
  }

  /// Resolves a placeholder name for one request: `$path.id`, `$query.q`,
  /// `$header.name`, `$body` or `$body.a.b` (a field of a JSON body),
  /// `$method`, then the table's variables, then the dynamic variables
  /// (`$guid`, `$timestamp`…).
  static String? Function(String) _lookup(
    HttpRequest req,
    MockMatch match,
    Map<String, String> vars,
    Uint8List? body,
  ) {
    Object? decoded;
    var triedDecode = false;
    String? bodyText;
    return (String name) {
      if (name.startsWith(r'$')) {
        if (name.startsWith(r'$path.')) {
          return match.param(name.substring(6)) ?? '';
        }
        if (name.startsWith(r'$query.')) {
          try {
            return req.uri.queryParameters[name.substring(7)] ?? '';
          } catch (_) {
            return '';
          }
        }
        if (name.startsWith(r'$header.')) {
          return req.headers.value(name.substring(8)) ?? '';
        }
        if (name == r'$method') return req.method;
        if (name == r'$body' || name.startsWith(r'$body.')) {
          if (body == null) return '';
          bodyText ??= utf8.decode(body, allowMalformed: true);
          if (name == r'$body') return bodyText;
          if (!triedDecode) {
            triedDecode = true;
            try {
              decoded = jsonDecode(bodyText!);
            } catch (_) {}
          }
          Object? at = decoded;
          for (final key in name.substring(6).split('.')) {
            if (at is Map) {
              at = at[key];
            } else if (at is List) {
              final i = int.tryParse(key);
              at = i != null && i >= 0 && i < at.length ? at[i] : null;
            } else {
              at = null;
            }
            if (at == null) break;
          }
          return switch (at) {
            null => '',
            String() => at,
            Map() || List() => jsonEncode(at),
            _ => '$at',
          };
        }
        return vars[name] ?? dynamicVariable(name);
      }
      return vars[name];
    };
  }
}

final _placeholder = RegExp(r'\{\{([^{}]+)\}\}');

/// Replaces each `{{name}}` in [input] with what [lookup] returns for it;
/// a name it does not know is left as written.
String fillPlaceholders(String input, String? Function(String name) lookup) {
  if (!input.contains('{{')) return input;
  return input.replaceAllMapped(
    _placeholder,
    (m) => lookup(m.group(1)!.trim()) ?? m.group(0)!,
  );
}
