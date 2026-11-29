import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../config.dart';
import '../errors.dart';

/// What the package calls itself in `User-Agent`.
const packageUserAgent = 'dhiva_cloud/0.1.0';

/// The one place the package reaches the network from.
///
/// Every HTTP request and the event feed's WebSocket leave through here,
/// which is what lets a test replace the three ways out (HTTP client,
/// socket connector, WebSocket connector) and prove a signed-out client
/// uses none of them. Nothing is opened until the first request: making a
/// [Wire] creates no client and no socket.
class Wire {
  /// Creates the wire for [config].
  Wire(this.config);

  /// The configuration requests are made under.
  final DhivaCloudConfig config;

  HttpClient? _io;
  http.Client? _owned;
  bool _closed = false;

  HttpClient get _ioClient {
    final existing = _io;
    if (existing != null) return existing;
    final client = HttpClient()..userAgent = packageUserAgent;
    final connector = config.socketConnector;
    if (connector != null) client.connectionFactory = connector;
    return _io = client;
  }

  http.Client get _client =>
      config.httpClient ?? (_owned ??= IOClient(_ioClient));

  /// Sends [request] and reads the whole answer.
  ///
  /// Throws [NetworkException] when the server cannot be reached, the
  /// connection breaks, or the answer takes longer than [timeout] (the
  /// configured request timeout when null). An HTTP error status is not an
  /// exception here; the caller reads it.
  Future<http.Response> send(
    http.BaseRequest request, {
    Duration? timeout,
  }) async {
    if (_closed) throw StateError('The cloud client has been closed.');
    final limit = timeout ?? config.requestTimeout;
    request.headers.putIfAbsent('user-agent', () => packageUserAgent);
    request.headers.putIfAbsent('accept', () => 'application/json');
    try {
      final streamed = await _client.send(request).timeout(limit);
      return await http.Response.fromStream(streamed).timeout(limit);
    } on TimeoutException catch (e) {
      throw NetworkException('The server took too long to answer.', cause: e);
    } on http.ClientException catch (e) {
      throw NetworkException('Could not reach the server.', cause: e);
    } on IOException catch (e) {
      throw NetworkException('Could not reach the server.', cause: e);
    }
  }

  /// Opens a WebSocket to [url], which must be `ws` or `wss`.
  ///
  /// Throws [NetworkException] when it cannot be opened, whatever the
  /// reason: `dart:io` does not say whether a refused upgrade was a `401`.
  Future<WebSocket> openWebSocket(Uri url, Map<String, String> headers) async {
    if (_closed) throw StateError('The cloud client has been closed.');
    final all = {'user-agent': packageUserAgent, ...headers};
    try {
      final custom = config.webSocketConnector;
      final socket = custom != null
          ? custom(url, all)
          : WebSocket.connect(
              url.toString(),
              headers: all,
              customClient: _ioClient,
            );
      return await socket.timeout(config.requestTimeout);
    } on TimeoutException catch (e) {
      throw NetworkException('The event feed took too long to open.', cause: e);
    } on IOException catch (e) {
      throw NetworkException('Could not open the event feed.', cause: e);
    } on http.ClientException catch (e) {
      throw NetworkException('Could not open the event feed.', cause: e);
    }
  }

  /// Releases the client the package made. A client the app injected is the
  /// app's to close.
  void close() {
    if (_closed) return;
    _closed = true;
    _owned?.close();
    _io?.close(force: true);
  }
}
