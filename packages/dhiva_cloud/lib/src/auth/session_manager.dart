import 'dart:async';

import 'package:http/http.dart' as http;

import '../api/error_mapping.dart';
import '../config.dart';
import '../errors.dart';
import '../net/wire.dart';
import 'auth_state.dart';
import 'token_store.dart';

/// Keeps the session: loads it, hands out a live access token, rotates it,
/// and ends it. Everything else in the package asks here for a token, and
/// gets [NotSignedInException] before any request when there is none.
///
/// Not part of the public API; apps use `Auth`.
class SessionManager {
  /// Creates the manager. Reads nothing until asked.
  SessionManager(this._config, this._wire);

  final DhivaCloudConfig _config;
  final Wire _wire;

  final _states = StreamController<AuthState>.broadcast();
  final _endHooks = <Future<void> Function()>[];

  AuthState _state = const SignedOut();
  StoredSession? _session;
  bool _loaded = false;
  bool _ending = false;
  int _epoch = 0;
  Future<void>? _loading;
  Future<StoredSession>? _refreshing;
  Future<void>? _signingOut;

  /// The current state.
  AuthState get state => _state;

  /// The current session's identity, which changes whenever a session
  /// begins or ends; rotating tokens leaves it alone. Work that must not
  /// outlive its session (a sync writing state that sign-out has just
  /// cleared) captures it with [requireEpoch] and checks it with
  /// [checkEpoch] before each write.
  int get epoch => _epoch;

  /// The [epoch] of the session there is now. Throws
  /// [NotSignedInException] (or [SessionExpiredException]) when there is
  /// none. Local only.
  Future<int> requireEpoch() async {
    await _require();
    return _epoch;
  }

  /// Throws unless the session [epoch] identified is still the live one.
  void checkEpoch(int epoch) {
    if (_ending || _session == null || epoch != _epoch) {
      throw _state is SessionExpired
          ? const SessionExpiredException()
          : const NotSignedInException();
    }
  }

  /// Every change of [state], to any number of listeners.
  Stream<AuthState> get states => _states.stream;

  /// Whether a session is in memory and not on its way out. Synchronous,
  /// for code that must decide without yielding.
  bool get hasSession => _session != null && !_ending;

  /// Runs [hook] during sign-out, after requests have stopped being given
  /// tokens and before the stores are cleared. Sync engines use it to
  /// stop writing state that is about to be forgotten.
  void addSessionEndHook(Future<void> Function() hook) => _endHooks.add(hook);

  /// Undoes [addSessionEndHook].
  void removeSessionEndHook(Future<void> Function() hook) =>
      _endHooks.remove(hook);

  /// The stored session, read from the token store the first time. Local
  /// only: no request is made.
  Future<StoredSession?> load() async {
    if (!_loaded) await (_loading ??= _readStore());
    return _session;
  }

  Future<void> _readStore() async {
    try {
      final stored = await _readMatching();
      // A sign-in or sign-out that finished meanwhile knows better.
      if (_loaded) return;
      _session = stored;
      _loaded = true;
      if (stored != null) _emit(SignedIn(stored.account));
    } finally {
      _loading = null;
    }
  }

  /// A session stored for another server or another app is not ours to
  /// use: its tokens must never be sent to the address configured now.
  Future<StoredSession?> _readMatching() async {
    final stored = await _config.tokenStore.read();
    if (stored == null) return null;
    final ours =
        stored.baseUrl == _config.baseUrl.toString() &&
        stored.clientId == _config.clientId;
    return ours ? stored : null;
  }

  Future<StoredSession> _require() async {
    if (_ending) throw const NotSignedInException();
    final session = await load();
    if (session == null || _ending) {
      throw _state is SessionExpired
          ? const SessionExpiredException()
          : const NotSignedInException();
    }
    return session;
  }

  /// An access token that is good for at least the configured margin,
  /// refreshing first when the stored one is about to expire.
  Future<String> accessToken() async {
    final session = await _require();
    if (!_expiresSoon(session)) return session.accessToken;
    return (await _refresh(rejected: null)).accessToken;
  }

  /// The token to retry with after the server answered `401` to
  /// [rejected]. If another request has refreshed in the meantime its
  /// result is used; otherwise this one refreshes.
  Future<String> accessTokenAfterRejection(String rejected) async {
    final session = await _require();
    if (session.accessToken != rejected) return session.accessToken;
    return (await _refresh(rejected: rejected)).accessToken;
  }

  bool _expiresSoon(StoredSession session) => !_config.clock().isBefore(
    session.accessExpiresAt.subtract(_config.refreshBeforeExpiry),
  );

  /// One refresh at a time: every caller that arrives while one is in
  /// flight waits for it and shares its result. A second, concurrent use
  /// of the same refresh token would look like theft to the server.
  Future<StoredSession> _refresh({required String? rejected}) =>
      _refreshing ??= _rotate(rejected).whenComplete(() => _refreshing = null);

  Future<StoredSession> _rotate(String? rejected) async {
    var current = _session;
    if (current == null) throw const NotSignedInException();

    // Another window of the same app shares the store and may have
    // rotated already. Its tokens are the live ones; ours are spent.
    final stored = await _readMatching();
    if (stored == null) {
      _session = null;
      _epoch++;
      _emit(const SignedOut());
      throw const NotSignedInException();
    }
    if (stored.refreshToken != current.refreshToken) {
      _session = current = stored;
      if (stored.accessToken != rejected && !_expiresSoon(stored)) {
        return stored;
      }
    }

    final Map<String, Object?> json;
    try {
      json = await _requestRotation(current.refreshToken);
    } on OAuthException catch (e) {
      if (e.error != 'invalid_grant') rethrow;
      final latest = await _readMatching();
      if (latest != null && latest.refreshToken != current.refreshToken) {
        return _session = latest;
      }
      await _expire();
      throw const SessionExpiredException();
    }

    final next = current.rotated(
      accessToken: json['access_token'] as String,
      refreshToken: json['refresh_token'] as String,
      accessExpiresAt: _expiryOf(json),
      scope: json['scope'] as String? ?? current.scope,
    );
    // Memory first: if sign-out is under way it must revoke these tokens,
    // not the pair they replaced.
    _session = next;
    if (_ending) throw const NotSignedInException();
    try {
      await _config.tokenStore.write(next);
    } on Object catch (e) {
      // This run carries on with the new pair in memory; the next start
      // finds the old pair, whose refresh the server then refuses.
      throw LocalStoreException(
        'The renewed session could not be stored.',
        cause: e,
      );
    }
    return next;
  }

  /// Asks for a rotation, and asks once more if the answer never arrived.
  ///
  /// A lost answer leaves the client holding a token the server has
  /// already replaced. The server accepts that previous token one more
  /// time within a minute, so a single retry with the same token is right
  /// whether or not the first request got through.
  Future<Map<String, Object?>> _requestRotation(String refreshToken) async {
    final form = {
      'grant_type': 'refresh_token',
      'client_id': _config.clientId,
      'refresh_token': refreshToken,
    };
    try {
      return await tokenRequest(form);
    } on NetworkException {
      // Fall through to the one retry.
    } on ServerException {
      // A gateway may have failed after the server had answered.
    }
    return tokenRequest(form);
  }

  /// `POST /oauth/token` with [form]. Returns the token response, or
  /// throws [OAuthException] for an RFC 6749 error, [RateLimitedException]
  /// or [ServerException] by status, and [NetworkException] when there
  /// was no answer.
  Future<Map<String, Object?>> tokenRequest(Map<String, String> form) async {
    final request = http.Request('POST', _config.endpoint('/oauth/token'))
      ..bodyFields = form;
    final response = await _wire.send(request);
    final json = jsonObjectOf(response);
    final status = response.statusCode;
    if (status == 200) {
      if (json != null &&
          json['access_token'] is String &&
          json['refresh_token'] is String) {
        return json;
      }
      throw const NetworkException(
        'The server sent something that is not a token response.',
      );
    }
    final error = json?['error'];
    // The rate limiter in front of every route answers in the platform's
    // shape, the token endpoint itself in the OAuth one.
    if (error is! String) throw apiExceptionFrom(response);
    final description = json?['error_description'] as String? ?? 'HTTP $status';
    if (status == 429) {
      throw RateLimitedException(
        code: error,
        message: description,
        retryAfter: retryAfterOf(response) ?? const Duration(seconds: 60),
      );
    }
    if (status >= 500) {
      throw ServerException(status: status, code: error, message: description);
    }
    throw OAuthException(
      status: status,
      error: error,
      description: description,
    );
  }

  /// When the access token in [tokenResponse] stops working.
  DateTime expiryOf(Map<String, Object?> tokenResponse) =>
      _expiryOf(tokenResponse);

  DateTime _expiryOf(Map<String, Object?> json) {
    final seconds = (json['expires_in'] as num?)?.toInt() ?? 3600;
    return _config.clock().add(Duration(seconds: seconds));
  }

  /// Shows that the browser is open and the listener is waiting.
  void signInStarted() => _emit(const SigningIn());

  /// Puts the state back after a sign-in that did not finish.
  void signInAbandoned() {
    if (_state is SigningIn) _emit(const SignedOut());
  }

  /// Stores a session just obtained by signing in and announces it.
  Future<void> establish(StoredSession session) async {
    await _config.tokenStore.write(session);
    _session = session;
    _loaded = true;
    _epoch++;
    _emit(SignedIn(session.account));
  }

  /// The server refused the refresh token. Sync state is kept: signing in
  /// again carries on from it.
  Future<void> _expire() async {
    _session = null;
    _loaded = true;
    _epoch++;
    try {
      await _config.tokenStore.clear();
    } finally {
      _emit(const SessionExpired());
    }
  }

  /// Tells the server to end the grant [token] belongs to. Never throws
  /// for an unreachable server: signing out must work offline.
  Future<void> revoke(String token) async {
    final request = http.Request('POST', _config.endpoint('/oauth/revoke'))
      ..bodyFields = {'token': token};
    final limit = _config.requestTimeout < const Duration(seconds: 10)
        ? _config.requestTimeout
        : const Duration(seconds: 10);
    try {
      await _wire.send(request, timeout: limit);
    } on NetworkException {
      // The grant stays listed under "Connected apps" until it idles out
      // or the person removes it there; nothing local depends on it.
    }
  }

  /// Revokes the session with the server, then forgets the tokens and all
  /// sync state, whether or not the server could be reached. With no
  /// session there is nothing to revoke and no request is made.
  Future<void> signOut() =>
      _signingOut ??= _endSession().whenComplete(() => _signingOut = null);

  Future<void> _endSession() async {
    try {
      await load();
    } catch (_) {
      // A store that cannot be read is cleared below all the same.
    }
    _ending = true;
    _epoch++;
    try {
      try {
        await _refreshing;
      } catch (_) {
        // Whatever the refresh did, the session is ending.
      }
      for (final hook in List.of(_endHooks)) {
        try {
          await hook().timeout(const Duration(seconds: 5));
        } catch (_) {
          // An engine that will not stop still finds its writes refused.
        }
      }
      final session = _session;
      if (session != null) await revoke(session.refreshToken);
    } finally {
      _session = null;
      _loaded = true;
      try {
        await _config.tokenStore.clear();
      } finally {
        try {
          await _config.syncStateStore.clear();
        } finally {
          _ending = false;
          _emit(const SignedOut());
        }
      }
    }
  }

  void _emit(AuthState next) {
    if (next == _state) return;
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }

  /// Stops announcing state changes.
  Future<void> dispose() => _states.close();
}
