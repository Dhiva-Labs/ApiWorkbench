import '../api/models.dart';

/// Whether anyone is signed in, as the app should show it.
///
/// Exactly one of [SignedOut], [SigningIn], [SignedIn] and
/// [SessionExpired]; a `switch` over it is checked for completeness.
sealed class AuthState {
  const AuthState();

  /// Whether requests can be made right now.
  bool get isSignedIn => this is SignedIn;
}

/// Nobody is signed in. The package is making no requests.
final class SignedOut extends AuthState {
  /// Creates the state.
  const SignedOut();

  @override
  bool operator ==(Object other) => other is SignedOut;

  @override
  int get hashCode => 1;

  @override
  String toString() => 'SignedOut';
}

/// The browser is open and the package is waiting for the person to come
/// back from it. Only the loopback listener is running.
final class SigningIn extends AuthState {
  /// Creates the state.
  const SigningIn();

  @override
  bool operator ==(Object other) => other is SigningIn;

  @override
  int get hashCode => 2;

  @override
  String toString() => 'SigningIn';
}

/// [account] is signed in.
final class SignedIn extends AuthState {
  /// Creates the state.
  const SignedIn(this.account);

  /// The person who signed in, as the server described them at the time.
  final User account;

  @override
  bool operator ==(Object other) =>
      other is SignedIn && other.account == account;

  @override
  int get hashCode => account.hashCode;

  @override
  String toString() => 'SignedIn(${account.email})';
}

/// The server ended the session and the tokens have been cleared. Nobody
/// is signed in; unlike [SignedOut], the person did not ask for that and
/// should be told. Signing in again picks sync up where it stopped.
final class SessionExpired extends AuthState {
  /// Creates the state.
  const SessionExpired();

  @override
  bool operator ==(Object other) => other is SessionExpired;

  @override
  int get hashCode => 3;

  @override
  String toString() => 'SessionExpired';
}
