import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A WebSocket server on 127.0.0.1 for flow tests. On connect it sends
/// `{"type":"welcome","token":"t-123"}`, then answers:
///
/// - `ping` → `pong`
/// - `burst` → `a`, `b`, `c` at once
/// - `{"op":"subscribe","token":T}` → `tick 1`, `tick 2`, `tick 3` when T is
///   `t-123`, else `{"error":"bad token"}`
/// - `bye` → closes with code 1000
/// - `echo:<text>` → `<text>`
/// - `many:<n>` → `item 1` … `item n`
/// - `long:<n>` → one message of n `x` characters
/// - anything else → `{"echo": <text>}`
class FlowWsServer {
  FlowWsServer._(this.server);

  final HttpServer server;
  int get port => server.port;
  String get url => 'ws://127.0.0.1:$port/ws';

  /// Text frames the server received, in order.
  final List<String> received = [];

  /// Headers of each upgrade request.
  final List<HttpHeaders> handshakes = [];

  static Future<FlowWsServer> start({bool welcome = true}) async {
    final s = FlowWsServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    s.server.listen((req) async {
      if (!WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.statusCode = 400;
        await req.response.close();
        return;
      }
      s.handshakes.add(req.headers);
      final ws = await WebSocketTransformer.upgrade(req);
      if (welcome) ws.add('{"type":"welcome","token":"t-123"}');
      ws.listen((data) {
        if (data is! String) {
          ws.add(data);
          return;
        }
        s.received.add(data);
        if (data == 'ping') {
          ws.add('pong');
        } else if (data == 'burst') {
          ws
            ..add('a')
            ..add('b')
            ..add('c');
        } else if (data == 'bye') {
          ws.close(1000, 'bye');
        } else if (data.startsWith('echo:')) {
          ws.add(data.substring(5));
        } else if (data.startsWith('many:')) {
          final n = int.parse(data.substring(5));
          for (var i = 1; i <= n; i++) {
            ws.add('item $i');
          }
        } else if (data.startsWith('long:')) {
          ws.add('x' * int.parse(data.substring(5)));
        } else {
          Object? json;
          try {
            json = jsonDecode(data);
          } catch (_) {}
          if (json is Map && json['op'] == 'subscribe') {
            if (json['token'] == 't-123') {
              for (var i = 1; i <= 3; i++) {
                ws.add('tick $i');
              }
            } else {
              ws.add('{"error":"bad token"}');
            }
          } else {
            ws.add(jsonEncode({'echo': data}));
          }
        }
      });
    });
    return s;
  }

  Future<void> close() => server.close(force: true);
}

/// A Server-Sent Events server on 127.0.0.1:
///
/// - `/events`: a `greeting` event with JSON, a plain `message`, a `tick`
///   event, then the stream ends.
/// - `/open`: one `ready` event, then stays open.
/// - `/missing`: 404.
class FlowSseServer {
  FlowSseServer._(this.server);

  final HttpServer server;
  int get port => server.port;
  String get base => 'http://127.0.0.1:$port';

  /// Headers of each request.
  final List<HttpHeaders> requests = [];

  static Future<FlowSseServer> start() async {
    final s = FlowSseServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    s.server.listen((req) async {
      s.requests.add(req.headers);
      final res = req.response;
      switch (req.uri.path) {
        case '/events':
          res.headers.contentType = ContentType('text', 'event-stream');
          res.bufferOutput = false;
          res.write('event: greeting\ndata: {"hello":"world","n":1}\n\n');
          await res.flush();
          res.write('data: plain text\n\n');
          res.write('event: tick\ndata: 1\n\n');
          await res.flush();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await res.close();
        case '/open':
          res.headers.contentType = ContentType('text', 'event-stream');
          res.bufferOutput = false;
          res.write('event: ready\ndata: {"ok":true}\n\n');
          await res.flush();
        // Left open until the client goes away or the server closes.
        default:
          res.statusCode = 404;
          res.write('no such stream');
          await res.close();
      }
    });
    return s;
  }

  Future<void> close() => server.close(force: true);
}
