import 'dart:convert';

import '../api/models.dart';

/// One signed-in session: both tokens, when the access token dies, and who
/// signed in. It is written and replaced as a single value, so the store
/// can never hold the access token of one rotation next to the refresh
/// token of another.
class StoredSession {
  /// Creates a session record.
  const StoredSession({
    required this.baseUrl,
    required this.clientId,
    required this.accessToken,
    required this.refreshToken,
    required this.accessExpiresAt,
    required this.scope,
    required this.account,
  });

  /// Reads what [toJson] wrote. Throws [FormatException] on anything else.
  factory StoredSession.fromJson(Map<String, Object?> json) {
    try {
      return StoredSession(
        baseUrl: json['base_url'] as String,
        clientId: json['client_id'] as String,
        accessToken: json['access_token'] as String,
        refreshToken: json['refresh_token'] as String,
        accessExpiresAt: DateTime.parse(
          json['access_expires_at'] as String,
        ).toUtc(),
        scope: json['scope'] as String? ?? '',
        account: User.fromJson(json['account'] as Map<String, Object?>),
      );
    } on TypeError {
      throw const FormatException('Not a stored Dhiva Cloud session.');
    }
  }

  /// Reads what [encode] wrote.
  factory StoredSession.decode(String text) {
    final Object? json = jsonDecode(text);
    if (json is! Map<String, Object?>) {
      throw const FormatException('Not a stored Dhiva Cloud session.');
    }
    return StoredSession.fromJson(json);
  }

  /// The server the tokens belong to. Tokens are never sent anywhere else:
  /// a session stored for another address reads as signed out.
  final String baseUrl;

  /// The OAuth client the tokens were issued to.
  final String clientId;

  /// The bearer token for API requests. Lasts about an hour.
  final String accessToken;

  /// Trades for a new pair. Replaced on every use.
  final String refreshToken;

  /// When [accessToken] stops working.
  final DateTime accessExpiresAt;

  /// The space-separated scopes the person granted.
  final String scope;

  /// Who signed in, kept so the app can show it without a request.
  final User account;

  /// The same session after a rotation.
  StoredSession rotated({
    required String accessToken,
    required String refreshToken,
    required DateTime accessExpiresAt,
    required String scope,
  }) => StoredSession(
    baseUrl: baseUrl,
    clientId: clientId,
    accessToken: accessToken,
    refreshToken: refreshToken,
    accessExpiresAt: accessExpiresAt,
    scope: scope,
    account: account,
  );

  /// A JSON map holding the whole session.
  Map<String, Object?> toJson() => {
    'base_url': baseUrl,
    'client_id': clientId,
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'access_expires_at': accessExpiresAt.toUtc().toIso8601String(),
    'scope': scope,
    'account': account.toJson(),
  };

  /// One string holding the whole session, for a keychain entry.
  String encode() => jsonEncode(toJson());

  /// Never prints the tokens.
  @override
  String toString() => 'StoredSession(${account.email} at $baseUrl)';
}

/// Where the session is kept between runs.
///
/// Each app implements this over its own secure storage (the system
/// keychain, `flutter_secure_storage`, …), keeping [StoredSession.encode]
/// under **one** key so a rotation replaces both tokens together.
///
/// The package reads the store when the app asks about the session and
/// writes it after sign-in and after every rotation. It makes no network
/// request of its own.
abstract interface class TokenStore {
  /// The stored session, or null when there is none.
  Future<StoredSession?> read();

  /// Replaces whatever is stored with [session].
  Future<void> write(StoredSession session);

  /// Forgets the session. Clearing an empty store is not an error.
  Future<void> clear();
}

/// A [TokenStore] that forgets everything when the process ends. For tests
/// and for tools that sign in afresh each run.
class MemoryTokenStore implements TokenStore {
  /// Creates a store, optionally already holding [initial].
  MemoryTokenStore([StoredSession? initial]) : _session = initial;

  StoredSession? _session;

  /// How many times [write] has been called. Lets a test count rotations.
  int writes = 0;

  @override
  Future<StoredSession?> read() async => _session;

  @override
  Future<void> write(StoredSession session) async {
    writes++;
    _session = session;
  }

  @override
  Future<void> clear() async => _session = null;
}
