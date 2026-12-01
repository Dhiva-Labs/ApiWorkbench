import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../api/error_mapping.dart';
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
  final _handshakes = <HttpClient>{};
  bool _closed = false;

  HttpClient get _ioClient => _io ??= _newIoClient();

  HttpClient _newIoClient() {
    final client = HttpClient()..userAgent = packageUserAgent;
    final connector = config.socketConnector;
    if (connector != null) client.connectionFactory = connector;
    return client;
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
  /// Throws the [ApiException] the server's answer makes when it refuses
  /// the upgrade, as for any other request: a [RateLimitedException] with
  /// code `too_many_feeds` when the account already has as many live feeds
  /// open as the server allows. An app's own
  /// [DhivaCloudConfig.webSocketConnector] can report only the status, in
  /// a [WebSocketException]; the code is then made from it. Throws
  /// [NetworkException] when the server cannot be reached or does not
  /// answer with an upgrade.
  Future<WebSocket> openWebSocket(Uri url, Map<String, String> headers) async {
    if (_closed) throw StateError('The cloud client has been closed.');
    final all = {'user-agent': packageUserAgent, ...headers};
    final custom = config.webSocketConnector;
    final HttpClient? client;
    final Future<WebSocket> opening;
    if (custom != null) {
      client = null;
      opening = _openWith(custom, url, all);
    } else {
      client = _newIoClient();
      _handshakes.add(client);
      opening = _handshake(client, url, all);
    }
    try {
      return await opening.timeout(config.requestTimeout);
    } on TimeoutException catch (e) {
      // dart:io gives up on an answer that never comes only when the
      // connection breaks, so a handshake left running would hold its
      // connection for as long as whatever answered keeps it open: one
      // more for every attempt. Ending its client ends it.
      client?.close(force: true);
      // A feed that opens after all would hold one of the account's places
      // with nobody reading it.
      unawaited(
        opening.then(
          (socket) => socket.close(WebSocketStatus.goingAway),
          onError: (Object _) {},
        ),
      );
      throw NetworkException('The event feed took too long to open.', cause: e);
    } on IOException catch (e) {
      throw NetworkException('Could not open the event feed.', cause: e);
    } on http.ClientException catch (e) {
      throw NetworkException('Could not open the event feed.', cause: e);
    }
  }

  static Future<WebSocket> _openWith(
    WebSocketConnector connect,
    Uri url,
    Map<String, String> headers,
  ) async {
    try {
      return await connect(url, headers);
    } on WebSocketException catch (e) {
      final status = e.httpStatusCode;
      if (status == null || status < 400) rethrow;
      throw apiExceptionFrom(http.Response('', status));
    }
  }

  /// The client's half of the WebSocket opening handshake (RFC 6455, 4.1),
  /// as `WebSocket.connect` performs it, except that a refusal is read like
  /// any other answer and a redirect is not followed. `WebSocket.connect`
  /// keeps only the refusal's status, and the feed watcher needs the code
  /// and `Retry-After`: `429 too_many_feeds` calls for a much longer wait
  /// than `429 rate_limited`. No compression is offered; the server does
  /// not support it.
  ///
  /// Each handshake has an HTTP client of its own, [client], closed when it
  /// ends, so the connection is never handed to another request: after
  /// refusing an upgrade a server may stop reading that connection as HTTP
  /// (dart:io's own server closes it), and the next request sent on it
  /// would fail.
  Future<WebSocket> _handshake(
    HttpClient client,
    Uri url,
    Map<String, String> headers,
  ) async {
    try {
      final key = base64Encode([
        for (var i = 0; i < 16; i++) _nonce.nextInt(256),
      ]);
      final request = await client.openUrl(
        'GET',
        url.replace(scheme: url.scheme == 'wss' ? 'https' : 'http'),
      );
      // The feed is never redirected; whatever answers with one is not it.
      request.followRedirects = false;
      headers.forEach(request.headers.set);
      request.headers
        ..set(HttpHeaders.connectionHeader, 'Upgrade')
        ..set(HttpHeaders.upgradeHeader, 'websocket')
        ..set('sec-websocket-key', key)
        ..set('sec-websocket-version', '13')
        ..set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close();
      if (response.statusCode >= 400) {
        throw apiExceptionFrom(await _refusal(response));
      }
      if (response.statusCode != HttpStatus.switchingProtocols) {
        throw WebSocketException(
          'The server did not open the event feed.',
          response.statusCode,
        );
      }
      final connection = response.headers[HttpHeaders.connectionHeader] ?? [];
      final expected = base64Encode(
        sha1.convert(utf8.encode('$key$_webSocketGuid')).bytes,
      );
      if (!connection.any((v) => v.toLowerCase() == 'upgrade') ||
          response.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() !=
              'websocket' ||
          response.headers.value('sec-websocket-accept') != expected) {
        throw const WebSocketException(
          'The server answered the event feed with an invalid upgrade.',
        );
      }
      // Once detached, the socket is no longer the client's to close.
      return WebSocket.fromUpgradedSocket(
        await response.detachSocket(),
        serverSide: false,
        compression: CompressionOptions.compressionOff,
      );
    } finally {
      _handshakes.remove(client);
      client.close(force: true);
    }
  }

  /// [response] as an [http.Response] for [apiExceptionFrom], its body cut
  /// at [_refusalLimit]: an error in the platform's shape is far shorter.
  static Future<http.Response> _refusal(HttpClientResponse response) async {
    final body = BytesBuilder(copy: false);
    await for (final chunk in response) {
      final room = _refusalLimit - body.length;
      body.add(chunk.length > room ? chunk.sublist(0, room) : chunk);
      if (body.length >= _refusalLimit) break;
    }
    final headers = <String, String>{};
    response.headers.forEach(
      (name, values) => headers[name] = values.join(','),
    );
    return http.Response.bytes(
      body.takeBytes(),
      response.statusCode,
      headers: headers,
    );
  }

  static const _refusalLimit = 64 * 1024;

  /// The GUID RFC 6455 has the server hash with the client's key.
  static const _webSocketGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

  /// Only for the handshake's key, which needs to differ between
  /// connections, not to be secret.
  final _nonce = Random();

  /// Releases the client the package made. A client the app injected is the
  /// app's to close.
  void close() {
    if (_closed) return;
    _closed = true;
    _owned?.close();
    _io?.close(force: true);
    for (final client in _handshakes) {
      client.close(force: true);
    }
  }
}
