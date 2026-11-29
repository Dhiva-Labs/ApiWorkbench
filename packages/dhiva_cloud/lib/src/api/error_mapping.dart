import 'dart:convert';

import 'package:http/http.dart' as http;

import '../errors.dart';

/// The body of [response] as a JSON object, or null when it is not one.
Map<String, Object?>? jsonObjectOf(http.Response response) {
  if (response.bodyBytes.isEmpty) return null;
  try {
    final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
    return decoded is Map<String, Object?> ? decoded : null;
  } on FormatException {
    return null;
  }
}

/// How long [response] asks the caller to wait: the `Retry-After` header in
/// seconds, else `details.retry_after_secs`, else null.
Duration? retryAfterOf(
  http.Response response, [
  Map<String, Object?>? details,
]) {
  final header = int.tryParse(response.headers['retry-after']?.trim() ?? '');
  final fromBody = details?['retry_after_secs'];
  final seconds = header ?? (fromBody is num ? fromBody.toInt() : null);
  return (seconds == null || seconds < 0) ? null : Duration(seconds: seconds);
}

/// Turns an error answer in the platform's shape into the matching typed
/// exception. An answer in no known shape still becomes an [ApiException],
/// with a code made from the status.
ApiException apiExceptionFrom(http.Response response) {
  final status = response.statusCode;
  final error = jsonObjectOf(response)?['error'];
  var code = 'http_$status';
  var message = 'The server answered $status.';
  var details = const <String, Object?>{};
  if (error is Map<String, Object?>) {
    code = error['code'] as String? ?? code;
    message = error['message'] as String? ?? message;
    final d = error['details'];
    if (d is Map<String, Object?>) details = d;
  }

  if (status == 401) {
    return UnauthorizedException(
      code: code,
      message: message,
      details: details,
    );
  }
  if (status == 402 || code == 'plan_limit') {
    return PlanLimitException(code: code, message: message, details: details);
  }
  if (status == 403) {
    return code == 'insufficient_scope'
        ? InsufficientScopeException(
            code: code,
            message: message,
            details: details,
          )
        : ForbiddenException(code: code, message: message, details: details);
  }
  if (status == 404) {
    return NotFoundException(code: code, message: message, details: details);
  }
  if (status == 409) {
    return ConflictException(code: code, message: message, details: details);
  }
  if (status == 422) {
    return ValidationException(code: code, message: message, details: details);
  }
  if (status == 429) {
    return RateLimitedException(
      code: code,
      message: message,
      details: details,
      // The server always says; a minute is the window it counts in.
      retryAfter:
          retryAfterOf(response, details) ?? const Duration(seconds: 60),
    );
  }
  if (status >= 500) {
    return ServerException(
      status: status,
      code: code,
      message: message,
      details: details,
    );
  }
  return ApiException(
    status: status,
    code: code,
    message: message,
    details: details,
  );
}
