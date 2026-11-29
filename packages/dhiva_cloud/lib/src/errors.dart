/// The base of every error this package raises on purpose.
///
/// Catch this to handle anything the cloud can do wrong; catch a subtype to
/// tell the person something specific.
class DhivaCloudException implements Exception {
  /// Creates an error with a [message] fit to show a person.
  const DhivaCloudException(this.message);

  /// What went wrong, in plain words.
  final String message;

  @override
  String toString() => 'DhivaCloudException: $message';
}

/// A method that needs a session was called without one.
///
/// Raised before anything is sent: a signed-out app never touches the
/// network through this package.
class NotSignedInException extends DhivaCloudException {
  /// Creates the error.
  const NotSignedInException([super.message = 'Not signed in.']);

  @override
  String toString() => 'NotSignedInException: $message';
}

/// The server ended the session: the app was disconnected from the
/// dashboard, the account was disabled, or the sign-in went unused for too
/// long. The stored tokens have been cleared; the person must sign in again.
class SessionExpiredException extends NotSignedInException {
  /// Creates the error.
  const SessionExpiredException([
    super.message = 'The session has ended. Sign in again.',
  ]);

  @override
  String toString() => 'SessionExpiredException: $message';
}

/// The server could not be reached, or the connection failed part-way.
///
/// The request may or may not have been applied; everything in this package
/// that retries after one is safe to repeat.
class NetworkException extends DhivaCloudException {
  /// Creates the error, keeping the underlying [cause] for logs.
  const NetworkException(super.message, {this.cause});

  /// The lower-level error, when there was one.
  final Object? cause;

  @override
  String toString() => 'NetworkException: $message';
}

/// The server answered with an error in the platform's shape:
/// `{"error": {"code": "…", "message": "…", "details": {…}}}`.
class ApiException extends DhivaCloudException {
  /// Creates the error from the parts of the server's answer.
  const ApiException({
    required this.status,
    required this.code,
    required String message,
    this.details = const {},
  }) : super(message);

  /// The HTTP status.
  final int status;

  /// The platform's `snake_case` error code, e.g. `not_found`.
  final String code;

  /// Whatever the server put in `details`; empty when it sent none.
  final Map<String, Object?> details;

  /// Per-field messages from `details.fields`, keyed by field name. Empty
  /// when the error is not about particular fields.
  Map<String, String> get fieldErrors {
    final fields = details['fields'];
    if (fields is! Map) return const {};
    return {
      for (final entry in fields.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
  }

  @override
  String toString() => 'ApiException($status $code): $message';
}

/// `401` that a token refresh did not cure. The stored session is left
/// alone: one odd answer is not proof the session is gone.
class UnauthorizedException extends ApiException {
  /// Creates the error.
  const UnauthorizedException({
    required super.code,
    required super.message,
    super.details,
  }) : super(status: 401);
}

/// `429`: too many requests. Wait [retryAfter] before trying again.
class RateLimitedException extends ApiException {
  /// Creates the error.
  const RateLimitedException({
    required super.code,
    required super.message,
    required this.retryAfter,
    super.details,
  }) : super(status: 429);

  /// How long the server asked the caller to wait.
  final Duration retryAfter;
}

/// `402`: the organization's plan does not allow this.
class PlanLimitException extends ApiException {
  /// Creates the error.
  const PlanLimitException({
    required super.code,
    required super.message,
    super.details,
  }) : super(status: 402);

  /// The name of the limit that was reached, when the server gave one.
  String? get limit => details['limit'] as String?;
}

/// `403`: the person's role does not allow this.
class ForbiddenException extends ApiException {
  /// Creates the error.
  const ForbiddenException({
    required super.code,
    required super.message,
    super.details,
  }) : super(status: 403);
}

/// `403` with code `insufficient_scope`: the app's sign-in does not carry
/// the scope the route needs. Asking again will not help; a different app
/// registration or a dashboard session is needed.
class InsufficientScopeException extends ForbiddenException {
  /// Creates the error.
  const InsufficientScopeException({
    required super.code,
    required super.message,
    super.details,
  });

  /// The missing scope, e.g. `workspace:write`.
  String? get scope => details['scope'] as String?;
}

/// `404`: no such thing, or nothing the caller may see.
class NotFoundException extends ApiException {
  /// Creates the error.
  const NotFoundException({
    required super.code,
    required super.message,
    super.details,
  }) : super(status: 404);
}

/// `409`: the request collided with the current state on the server.
class ConflictException extends ApiException {
  /// Creates the error.
  const ConflictException({
    required super.code,
    required super.message,
    super.details,
  }) : super(status: 409);
}

/// `422`: the request was understood and refused; see [fieldErrors].
class ValidationException extends ApiException {
  /// Creates the error.
  const ValidationException({
    required super.code,
    required super.message,
    super.details,
  }) : super(status: 422);
}

/// `5xx`: the server failed. Nothing is known about whether the request
/// was applied.
class ServerException extends ApiException {
  /// Creates the error.
  const ServerException({
    required super.status,
    required super.code,
    required super.message,
    super.details,
  });
}

/// The token endpoint refused a request, in the RFC 6749 §5.2 shape:
/// `{"error": "…", "error_description": "…"}`.
class OAuthException extends DhivaCloudException {
  /// Creates the error.
  const OAuthException({
    required this.status,
    required this.error,
    required String description,
  }) : super(description);

  /// The HTTP status.
  final int status;

  /// The RFC 6749 error code, e.g. `invalid_grant`.
  final String error;

  @override
  String toString() => 'OAuthException($status $error): $message';
}

/// Signing in did not finish. The listener is closed and nothing is stored.
class SignInException extends DhivaCloudException {
  /// Creates the error.
  const SignInException(super.message);

  @override
  String toString() => 'SignInException: $message';
}

/// The person declined on the consent screen.
class SignInDeniedException extends SignInException {
  /// Creates the error.
  const SignInDeniedException([
    super.message = 'Access was declined in the browser.',
  ]);
}

/// Nobody finished signing in within the allowed time.
class SignInTimedOutException extends SignInException {
  /// Creates the error.
  const SignInTimedOutException([
    super.message = 'Signing in took too long. Try again.',
  ]);
}

/// The app called `cancelSignIn()`, or signed out, while waiting.
class SignInCancelledException extends SignInException {
  /// Creates the error.
  const SignInCancelledException([super.message = 'Sign-in was cancelled.']);
}

/// A store the app supplied (its `LocalDocStore` or `SyncStateStore`)
/// threw. The sync stopped there; nothing after that point was recorded,
/// so the next sync repeats it.
class LocalStoreException extends DhivaCloudException {
  /// Creates the error.
  const LocalStoreException(super.message, {this.cause});

  /// What the store threw.
  final Object? cause;

  @override
  String toString() => 'LocalStoreException: $message ($cause)';
}
