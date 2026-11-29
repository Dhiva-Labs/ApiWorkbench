import 'dart:convert';

import 'package:http/http.dart' as http;

import '../auth/session_manager.dart';
import '../config.dart';
import '../errors.dart';
import '../net/wire.dart';
import 'error_mapping.dart';

/// A successful answer from the API.
class ApiResponse {
  /// Creates the answer.
  const ApiResponse(this.status, this.json);

  /// The HTTP status, always 2xx.
  final int status;

  /// The decoded body; null when there was none.
  final Object? json;

  /// The body as a JSON object. Throws [NetworkException] when it is not
  /// one: an answer in the wrong shape is a broken exchange, not data.
  Map<String, Object?> get object {
    final value = json;
    if (value is Map<String, Object?>) return value;
    throw const NetworkException('The server sent an unexpected answer.');
  }

  /// The `items` of a list answer.
  List<Map<String, Object?>> get items {
    final list = object['items'];
    if (list is! List || list.any((item) => item is! Map<String, Object?>)) {
      throw const NetworkException('The server sent an unexpected answer.');
    }
    return list.cast<Map<String, Object?>>();
  }
}

/// Authenticated JSON requests to the API.
///
/// Asks the session for a token before building anything, so a signed-out
/// call fails with [NotSignedInException] without touching the network.
/// A `401` is answered by refreshing once and repeating the request.
class Transport {
  /// Creates the transport.
  Transport(this._config, this._sessions, this._wire);

  final DhivaCloudConfig _config;
  final SessionManager _sessions;
  final Wire _wire;

  /// The session requests are made under.
  SessionManager get sessions => _sessions;

  /// The wire requests leave through.
  Wire get wire => _wire;

  /// The configuration in use.
  DhivaCloudConfig get config => _config;

  /// Sends one request and returns its 2xx answer, or throws the typed
  /// error for anything else.
  ///
  /// The same request may be sent twice (after a `401`), so callers only
  /// use it for requests that are safe to repeat; every route this package
  /// calls is.
  Future<ApiResponse> send(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
  }) async {
    var token = await _sessions.accessToken();
    var response = await _once(method, path, query, body, token);
    if (response.statusCode == 401) {
      token = await _sessions.accessTokenAfterRejection(token);
      response = await _once(method, path, query, body, token);
    }
    final status = response.statusCode;
    if (status < 200 || status >= 300) throw apiExceptionFrom(response);
    if (response.bodyBytes.isEmpty) return ApiResponse(status, null);
    try {
      return ApiResponse(status, jsonDecode(utf8.decode(response.bodyBytes)));
    } on FormatException catch (e) {
      throw NetworkException('The server sent an unreadable answer.', cause: e);
    }
  }

  Future<http.Response> _once(
    String method,
    String path,
    Map<String, String>? query,
    Object? body,
    String token,
  ) {
    final request = http.Request(method, _config.endpoint(path, query))
      ..headers['authorization'] = 'Bearer $token';
    if (body != null) {
      request
        ..headers['content-type'] = 'application/json'
        ..bodyBytes = utf8.encode(jsonEncode(body));
    }
    return _wire.send(request);
  }
}
