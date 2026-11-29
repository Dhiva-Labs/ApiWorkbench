// Copied unchanged from developer-cloud: clients/dart/dhiva_cloud/test/support/fake_auth.dart
// (the dhiva_cloud package's in-process fake server). Keep it in step with
// that file rather than editing it here.

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// The time on both sides of a test: the fake server's token expiry and
/// the client's refresh decisions read the same clock.
class FakeClock {
  FakeClock([DateTime? start]) : now = start ?? DateTime.utc(2026, 11, 29, 9);

  DateTime now;

  DateTime call() => now;

  void advance(Duration by) => now = now.add(by);
}

class FakeUser {
  FakeUser(this.id, this.email, this.workspaceIds);

  final String id;
  final String email;
  final List<String> workspaceIds;
}

class FakeGrant {
  FakeGrant({
    required this.id,
    required this.clientId,
    required this.user,
    required this.scopes,
    required this.deviceName,
  });

  final String id;
  final String clientId;
  final FakeUser user;
  final List<String> scopes;
  final String? deviceName;
  late String accessToken;
  late DateTime accessExpiresAt;
  late String refreshToken;
  String? previousRefreshToken;
  late DateTime lastUsedAt;
  bool revoked = false;
}

class _Code {
  _Code(
    this.clientId,
    this.user,
    this.redirectUri,
    this.challenge,
    this.scopes,
    this.deviceName,
    this.expiresAt,
  );

  final String clientId;
  final FakeUser user;
  final String redirectUri;
  final String challenge;
  final List<String> scopes;
  final String? deviceName;
  final DateTime expiresAt;
  bool used = false;
}

/// The answer of the token endpoint: status and JSON body.
typedef TokenReply = (int, Map<String, Object?>);

/// The identity half of the fake server, following
/// `crates/dcloud-identity/src/oauth.rs`: one-time codes bound to a PKCE
/// challenge, hour-long access tokens, refresh tokens that rotate on every
/// use, one retry of the previous token within a minute, and reuse after
/// that revoking the grant.
class FakeAuth {
  FakeAuth(this.clock);

  final FakeClock clock;
  final _random = Random(7);

  final users = <String, FakeUser>{};
  final grants = <FakeGrant>[];
  final _codes = <String, _Code>{};
  final revokedTokens = <String>[];

  Duration accessLifetime = const Duration(hours: 1);
  Duration grace = const Duration(seconds: 60);
  int refreshCount = 0;

  /// Scopes each app may be given, as in the `oauth_clients` table.
  final clientScopes = <String, List<String>>{
    'apiworkbench': [
      'account:read',
      'workspace:read',
      'sync:read',
      'sync:write',
      'observe:write',
    ],
    'mockstudio': [
      'account:read',
      'workspace:read',
      'sync:read',
      'sync:write',
      'mock:read',
      'mock:write',
    ],
    'branchpilot': [
      'account:read',
      'workspace:read',
      'sync:read',
      'sync:write',
    ],
  };

  String _token(String prefix) =>
      '$prefix${base64Url.encode(List.generate(24, (_) => _random.nextInt(256))).replaceAll('=', '')}';

  FakeUser addUser(String email, List<String> workspaceIds) {
    final user = FakeUser('user-${users.length + 1}', email, workspaceIds);
    users[user.id] = user;
    return user;
  }

  /// What `POST /v1/oauth/authorize` does once the person approves.
  String issueCode({
    required FakeUser user,
    required String clientId,
    required String redirectUri,
    required String challenge,
    String? deviceName,
  }) {
    final code = _token('dc_code_');
    _codes[code] = _Code(
      clientId,
      user,
      redirectUri,
      challenge,
      clientScopes[clientId] ?? const [],
      deviceName,
      clock().add(const Duration(seconds: 60)),
    );
    return code;
  }

  FakeGrant? grantForAccess(String token) {
    for (final grant in grants) {
      if (grant.accessToken == token &&
          !grant.revoked &&
          grant.accessExpiresAt.isAfter(clock())) {
        return grant;
      }
    }
    return null;
  }

  TokenReply token(Map<String, String> form) {
    switch (form['grant_type']) {
      case 'authorization_code':
        return _exchange(form);
      case 'refresh_token':
        return _refresh(form);
      default:
        return _error('unsupported_grant_type', 'Use authorization_code.');
    }
  }

  TokenReply _exchange(Map<String, String> form) {
    final code = _codes[form['code']];
    final verifier = form['code_verifier'] ?? '';
    if (code == null || code.used || !code.expiresAt.isAfter(clock())) {
      return _error('invalid_grant', 'The code is invalid.');
    }
    code.used = true;
    final challenge = base64Url
        .encode(sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
    if (code.clientId != form['client_id'] ||
        code.redirectUri != form['redirect_uri'] ||
        challenge != code.challenge) {
      return _error('invalid_grant', 'The code is invalid.');
    }
    final grant = FakeGrant(
      id: 'grant-${grants.length + 1}',
      clientId: code.clientId,
      user: code.user,
      scopes: code.scopes,
      deviceName: code.deviceName,
    );
    grants.add(grant);
    _issue(grant);
    return _tokens(grant);
  }

  TokenReply _refresh(Map<String, String> form) {
    refreshCount++;
    final presented = form['refresh_token'];
    final clientId = form['client_id'];
    for (final grant in grants) {
      if (grant.refreshToken == presented &&
          grant.clientId == clientId &&
          !grant.revoked) {
        grant.previousRefreshToken = grant.refreshToken;
        _issue(grant);
        return _tokens(grant);
      }
    }
    for (final grant in grants) {
      if (grant.previousRefreshToken == presented &&
          grant.clientId == clientId &&
          !grant.revoked &&
          grant.lastUsedAt.isAfter(clock().subtract(grace))) {
        // A retry of a request whose answer was lost: once only.
        grant.previousRefreshToken = null;
        _issue(grant);
        return _tokens(grant);
      }
    }
    for (final grant in grants) {
      if (grant.previousRefreshToken == presented) grant.revoked = true;
    }
    return _error('invalid_grant', 'Sign in again.');
  }

  void _issue(FakeGrant grant) {
    grant.accessToken = _token('dc_at_');
    grant.refreshToken = _token('dc_rt_');
    grant.accessExpiresAt = clock().add(accessLifetime);
    grant.lastUsedAt = clock();
  }

  TokenReply _tokens(FakeGrant grant) => (
    200,
    {
      'access_token': grant.accessToken,
      'token_type': 'Bearer',
      'expires_in': accessLifetime.inSeconds,
      'refresh_token': grant.refreshToken,
      'scope': grant.scopes.join(' '),
    },
  );

  TokenReply _error(String error, String description) =>
      (400, {'error': error, 'error_description': description});

  /// `POST /oauth/revoke`: ends the grant either token belongs to.
  void revoke(String token) {
    revokedTokens.add(token);
    for (final grant in grants) {
      if (grant.accessToken == token || grant.refreshToken == token) {
        grant.revoked = true;
      }
    }
  }
}
