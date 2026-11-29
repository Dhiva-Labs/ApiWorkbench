import 'dart:async';
import 'dart:io';

import '../errors.dart';
import 'callback_pages.dart';
import 'pkce.dart';

/// What the browser brought back to the listener, with its request still
/// open so the page can say how the rest of sign-in went.
class LoopbackCallback {
  LoopbackCallback._(this._request, this.code, this.error);

  final HttpRequest _request;

  /// The one-time authorization code, when the person approved.
  final String? code;

  /// The OAuth error (`access_denied`, …), when they did not.
  final String? error;

  /// Sends [html] to the browser and finishes its request.
  Future<void> answer(String html, {int status = HttpStatus.ok}) =>
      _reply(_request, status, html);
}

/// A one-shot HTTP listener on `127.0.0.1`, on a port the system picks,
/// for the browser to return to after the consent screen (RFC 8252 §7.3).
///
/// It answers one path with one valid `state`, and refuses everything
/// else. It never reads a request body and never echoes input.
class LoopbackListener {
  LoopbackListener._(this._server, this.appName);

  /// The path the authorization server is asked to redirect to.
  static const callbackPath = '/callback';

  final HttpServer _server;

  /// Shown on the pages, when the app gave its name.
  final String? appName;

  Completer<LoopbackCallback>? _waiting;
  Timer? _timer;
  bool _closed = false;

  /// Starts listening. Binding to the loopback address by number involves
  /// no name lookup and no traffic leaves the machine.
  static Future<LoopbackListener> bind({String? appName}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return LoopbackListener._(server, appName);
  }

  /// The `redirect_uri` for this attempt.
  Uri get redirectUri => Uri(
    scheme: 'http',
    host: InternetAddress.loopbackIPv4.address,
    port: _server.port,
    path: callbackPath,
  );

  /// Waits for the browser to arrive with [expectedState].
  ///
  /// Requests for another path, with another method or with the wrong
  /// state get an error page and the wait goes on: they are not this
  /// sign-in, and something else on the machine must not be able to end
  /// it. Throws [SignInTimedOutException] after [timeout] and
  /// [SignInCancelledException] if [close] is called first.
  Future<LoopbackCallback> receive({
    required String expectedState,
    required Duration timeout,
  }) {
    if (_closed || _waiting != null) {
      throw StateError('A loopback listener waits for one callback only.');
    }
    final waiting = _waiting = Completer<LoopbackCallback>();
    _timer = Timer(timeout, () {
      if (!waiting.isCompleted) {
        waiting.completeError(const SignInTimedOutException());
      }
    });
    _server.listen(
      (request) => _handle(request, expectedState, waiting),
      onError: (Object _) {},
    );
    return waiting.future;
  }

  Future<void> _handle(
    HttpRequest request,
    String expectedState,
    Completer<LoopbackCallback> waiting,
  ) async {
    try {
      final Map<String, String> query;
      try {
        query = request.uri.queryParameters;
      } on FormatException {
        return await _reply(request, HttpStatus.badRequest, failedPage());
      }
      final expected =
          request.method == 'GET' &&
          request.uri.path == callbackPath &&
          _isLoopbackHost(request.headers.host) &&
          !waiting.isCompleted;
      if (!expected) {
        return await _reply(request, HttpStatus.notFound, notFoundPage());
      }
      if (!constantTimeEquals(query['state'] ?? '', expectedState)) {
        return await _reply(
          request,
          HttpStatus.badRequest,
          failedPage(appName: appName),
        );
      }
      final code = query['code'];
      final error = query['error'];
      waiting.complete(
        LoopbackCallback._(
          request,
          (code == null || code.isEmpty) ? null : code,
          error ?? ((code == null || code.isEmpty) ? 'invalid_request' : null),
        ),
      );
    } catch (_) {
      // A browser that hangs up mid-answer is its own business.
    }
  }

  /// A page on another site can point a hostname at 127.0.0.1; the real
  /// redirect always names the address itself.
  static bool _isLoopbackHost(String? host) =>
      host == '127.0.0.1' || host == 'localhost';

  /// Stops listening and drops any connection still open. Safe to call
  /// more than once; a wait in progress ends as cancelled.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) {
      waiting.completeError(const SignInCancelledException());
    }
    await _server.close(force: true);
  }
}

Future<void> _reply(HttpRequest request, int status, String html) async {
  final response = request.response;
  response.statusCode = status;
  response.headers
    ..contentType = ContentType('text', 'html', charset: 'utf-8')
    ..set(HttpHeaders.cacheControlHeader, 'no-store')
    ..set('referrer-policy', 'no-referrer')
    ..set('x-content-type-options', 'nosniff')
    ..set(
      'content-security-policy',
      "default-src 'none'; style-src 'unsafe-inline'",
    )
    ..set(HttpHeaders.connectionHeader, 'close');
  response.write(html);
  await response.close();
}
