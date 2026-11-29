import 'dart:io';

import 'package:http/http.dart' as http;

import 'auth/token_store.dart';
import 'sync/sync_state_store.dart';

/// Tells the time. Injected so tests can move it.
typedef Clock = DateTime Function();

/// Opens one outbound TCP connection for the package's own HTTP client.
/// The signature is that of `HttpClient.connectionFactory`.
typedef SocketConnector =
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    );

/// Opens the WebSocket to the workspace event feed.
typedef WebSocketConnector =
    Future<WebSocket> Function(Uri url, Map<String, String> headers);

DateTime _systemClock() => DateTime.now().toUtc();

/// Everything the client needs to know, and every piece it can be handed.
///
/// Nothing here is global and constructing it does no I/O.
class DhivaCloudConfig {
  /// Creates a configuration.
  ///
  /// [baseUrl] must be `https`, unless it points at this machine or
  /// [allowInsecureHttp] is set for a self-hosted server on a trusted
  /// network: tokens travel in request headers.
  DhivaCloudConfig({
    required Uri baseUrl,
    required this.clientId,
    required this.deviceName,
    required this.tokenStore,
    required this.syncStateStore,
    this.appName,
    this.scopes,
    this.httpClient,
    this.socketConnector,
    this.webSocketConnector,
    this.clock = _systemClock,
    this.requestTimeout = const Duration(seconds: 30),
    this.refreshBeforeExpiry = const Duration(seconds: 60),
    this.allowInsecureHttp = false,
  }) : baseUrl = _normalise(baseUrl, allowInsecureHttp) {
    if (clientId.isEmpty) {
      throw ArgumentError.value(clientId, 'clientId', 'Must not be empty.');
    }
  }

  /// Where the server is, without a trailing slash. The app supplies it; a
  /// self-hosted address is as good as any other.
  final Uri baseUrl;

  /// The app's OAuth client id: `apiworkbench`, `mockstudio` or
  /// `branchpilot`.
  final String clientId;

  /// What the person will see this install called under "Connected apps",
  /// e.g. the computer's name. Sent once, on the consent screen.
  final String deviceName;

  /// The app's name for the "you can return to …" page. Optional.
  final String? appName;

  /// Scopes to ask for. Null asks for everything the app is registered
  /// for. `account:read` is needed for sign-in to complete.
  final List<String>? scopes;

  /// The HTTP client for every request. When null the package makes its
  /// own, lazily, on the first request after sign-in.
  final http.Client? httpClient;

  /// How the package's own HTTP client and WebSocket open connections.
  /// Unused when both [httpClient] and [webSocketConnector] are given.
  final SocketConnector? socketConnector;

  /// How the event feed's WebSocket is opened. Null uses `dart:io`.
  final WebSocketConnector? webSocketConnector;

  /// Where tokens are kept. Each app brings its own secure storage.
  final TokenStore tokenStore;

  /// Where the sync engine keeps its cursor and per-document revisions.
  final SyncStateStore syncStateStore;

  /// The clock token expiry is measured against.
  final Clock clock;

  /// How long one request may take before it counts as a network failure.
  final Duration requestTimeout;

  /// The access token is refreshed this long before it expires, so a
  /// request does not leave with a token that dies on the way.
  final Duration refreshBeforeExpiry;

  /// Whether plain `http` to a host other than this machine is allowed.
  final bool allowInsecureHttp;

  /// The address of [path] on the server, with [query] if given.
  Uri endpoint(String path, [Map<String, String>? query]) {
    assert(path.startsWith('/'));
    return baseUrl.replace(
      path: '${baseUrl.path}$path',
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
  }

  static Uri _normalise(Uri url, bool allowInsecureHttp) {
    if (!url.hasScheme || url.host.isEmpty) {
      throw ArgumentError.value(url, 'baseUrl', 'Must be an absolute URL.');
    }
    final loopback = const {'localhost', '127.0.0.1', '::1'}.contains(url.host);
    final ok =
        url.scheme == 'https' ||
        (url.scheme == 'http' && (loopback || allowInsecureHttp));
    if (!ok) {
      throw ArgumentError.value(
        url,
        'baseUrl',
        'Must be https (http is allowed for this machine, or with '
            'allowInsecureHttp).',
      );
    }
    if (url.hasQuery || url.hasFragment || url.userInfo.isNotEmpty) {
      throw ArgumentError.value(
        url,
        'baseUrl',
        'Must not carry a query, fragment or credentials.',
      );
    }
    var path = url.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return url.replace(path: path);
  }
}
