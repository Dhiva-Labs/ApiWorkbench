import 'dart:async';

import 'package:http/http.dart' as http;

import '../api/error_mapping.dart';
import '../api/models.dart';
import '../config.dart';
import '../errors.dart';
import '../net/wire.dart';
import 'auth_state.dart';
import 'callback_pages.dart';
import 'loopback.dart';
import 'pkce.dart';
import 'session_manager.dart';
import 'token_store.dart';

/// Shows [url] to the person in their browser. The app supplies this (for
/// example with `url_launcher`); the package never opens a browser itself.
typedef BrowserOpener = FutureOr<void> Function(Uri url);

/// Signing in and out, and who is signed in.
///
/// Sign-in is OAuth 2.0 authorization code with PKCE and a loopback
/// redirect (RFC 6749, 7636, 8252): the person signs in on the cloud's own
/// page in their browser, and the app never sees a password.
///
/// Until [signIn] is called this object does nothing on the network.
/// [restore], [state] and [signOut] with nobody signed in are local.
class Auth {
  /// Creates the sign-in service. Apps get one from `DhivaCloud.auth`.
  Auth(this._config, this._sessions, this._wire);

  final DhivaCloudConfig _config;
  final SessionManager _sessions;
  final Wire _wire;

  LoopbackListener? _listener;
  bool _signingIn = false;
  bool _cancelRequested = false;

  /// The state right now. It is [SignedOut] until [restore] (or any call
  /// that needs the session) has read the token store.
  AuthState get state => _sessions.state;

  /// Every change of [state]. A broadcast stream: listen as often as
  /// needed; it does not replay, so read [state] for the current value.
  Stream<AuthState> get states => _sessions.states;

  /// The signed-in person, or null.
  User? get account => switch (state) {
    SignedIn(:final account) => account,
    _ => null,
  };

  /// Reads the token store and reports whether a session is there. Call
  /// it once at start-up. It makes no request: a stored session is
  /// trusted until the server says otherwise.
  Future<AuthState> restore() async {
    await _sessions.load();
    return state;
  }

  /// Signs a person in through their browser and returns their account.
  ///
  /// Starts a listener on `127.0.0.1`, builds the authorization URL and
  /// hands it to [openBrowser]. When the browser comes back with a code,
  /// the code is exchanged, the tokens go to the `TokenStore`, and the
  /// browser is shown a page saying it can be closed. The listener is
  /// always closed before this returns or throws.
  ///
  /// Throws [SignInDeniedException] if the person declines,
  /// [SignInTimedOutException] after [timeout], [SignInCancelledException]
  /// after [cancelSignIn], and [OAuthException], [ApiException] or
  /// [NetworkException] if the exchange fails. Throws [StateError] if a
  /// sign-in is already running or someone is already signed in.
  Future<User> signIn({
    required BrowserOpener openBrowser,
    Duration timeout = const Duration(minutes: 5),
  }) async {
    if (_signingIn) throw StateError('A sign-in is already in progress.');
    _signingIn = true;
    _cancelRequested = false;
    LoopbackListener? listener;
    try {
      if (await _sessions.load() != null) {
        throw StateError('Already signed in. Call signOut() first.');
      }
      listener = _listener = await LoopbackListener.bind(
        appName: _config.appName,
      );
      if (_cancelRequested) throw const SignInCancelledException();
      _sessions.signInStarted();

      final pkce = Pkce.generate();
      final redirect = listener.redirectUri;
      final waiting = listener.receive(
        expectedState: pkce.state,
        timeout: timeout,
      );
      // If opening the browser throws, nobody is left to hear the wait
      // end; its error must not surface as an unhandled one.
      waiting.ignore();
      await openBrowser(authorizationUrl(pkce, redirect));
      final callback = await waiting;

      if (callback.code == null) {
        final denied = callback.error == 'access_denied';
        await _answer(
          callback,
          denied
              ? deniedPage(appName: _config.appName)
              : failedPage(appName: _config.appName),
        );
        throw denied
            ? const SignInDeniedException()
            : SignInException('The server reported: ${callback.error}.');
      }
      try {
        final session = await _exchange(callback.code!, pkce, redirect);
        if (_cancelRequested) {
          await _sessions.revoke(session.refreshToken);
          throw const SignInCancelledException();
        }
        try {
          await _sessions.establish(session);
        } on Object catch (e) {
          // Tokens nobody kept must not stay valid on the server.
          await _sessions.revoke(session.refreshToken);
          throw LocalStoreException(
            'The session could not be stored.',
            cause: e,
          );
        }
        await _answer(callback, signedInPage(appName: _config.appName));
        return session.account;
      } catch (_) {
        await _answer(callback, failedPage(appName: _config.appName));
        rethrow;
      }
    } finally {
      _sessions.signInAbandoned();
      _signingIn = false;
      _listener = null;
      await listener?.close();
    }
  }

  /// The address the browser is sent to. Public so an app can show or copy
  /// the link when it cannot open a browser.
  Uri authorizationUrl(Pkce pkce, Uri redirectUri) =>
      _config.endpoint('/oauth/authorize', {
        'response_type': 'code',
        'client_id': _config.clientId,
        'redirect_uri': redirectUri.toString(),
        'state': pkce.state,
        'code_challenge': pkce.challenge,
        'code_challenge_method': 'S256',
        'device_name': _config.deviceName,
        if (_config.scopes != null) 'scope': _config.scopes!.join(' '),
      });

  Future<StoredSession> _exchange(String code, Pkce pkce, Uri redirect) async {
    final tokens = await _sessions.tokenRequest({
      'grant_type': 'authorization_code',
      'client_id': _config.clientId,
      'code': code,
      'redirect_uri': redirect.toString(),
      'code_verifier': pkce.verifier,
    });
    final access = tokens['access_token'] as String;
    final refresh = tokens['refresh_token'] as String;
    final User account;
    try {
      account = await _whoIs(access);
    } catch (_) {
      // Tokens nobody will store should not stay valid.
      await _sessions.revoke(refresh);
      rethrow;
    }
    return StoredSession(
      baseUrl: _config.baseUrl.toString(),
      clientId: _config.clientId,
      accessToken: access,
      refreshToken: refresh,
      accessExpiresAt: _sessions.expiryOf(tokens),
      scope: tokens['scope'] as String? ?? '',
      account: account,
    );
  }

  Future<User> _whoIs(String accessToken) async {
    final request = http.Request('GET', _config.endpoint('/v1/me'))
      ..headers['authorization'] = 'Bearer $accessToken';
    final response = await _wire.send(request);
    if (response.statusCode != 200) throw apiExceptionFrom(response);
    final user = jsonObjectOf(response)?['user'];
    if (user is! Map<String, Object?>) {
      throw const NetworkException('The server sent an unreadable account.');
    }
    return User.fromJson(user);
  }

  Future<void> _answer(LoopbackCallback callback, String html) async {
    try {
      await callback.answer(html).timeout(const Duration(seconds: 5));
    } catch (_) {
      // The tab may be gone already; the outcome is reported to the app.
    }
  }

  /// Stops a [signIn] that is waiting. That call then throws
  /// [SignInCancelledException]. Does nothing when none is running.
  Future<void> cancelSignIn() async {
    if (!_signingIn) return;
    _cancelRequested = true;
    await _listener?.close();
  }

  /// Signs out: asks the server to revoke the session, then forgets the
  /// tokens and all sync state whether or not the server could be reached.
  ///
  /// Local documents are not touched in any way. With nobody signed in,
  /// no request is made.
  Future<void> signOut() async {
    await cancelSignIn();
    await _sessions.signOut();
  }
}
