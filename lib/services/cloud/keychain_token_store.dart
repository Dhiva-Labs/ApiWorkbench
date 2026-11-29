import 'package:dhiva_cloud/dhiva_cloud.dart';

import '../secret_store.dart';

/// Keeps the Dhiva Cloud session in the system keychain, as one item
/// holding both tokens, through the same [SecretStore] that keeps request
/// credentials, so its writes take turns with theirs. Never in the data
/// folder: without a keychain, writing throws and signing in fails with a
/// message rather than leave tokens in a file.
class KeychainTokenStore implements TokenStore {
  KeychainTokenStore(this._secrets);

  final SecretStore _secrets;

  /// The keychain item. Outside [SecretStore.keyPrefix], so the document
  /// entries never see it.
  static const key = 'apiworkbench.cloud.session';

  @override
  Future<StoredSession?> read() async {
    final text = await _secrets.readItem(key);
    if (text == null) return null;
    try {
      return StoredSession.decode(text);
    } on FormatException {
      return null; // a damaged entry is no session; signing in replaces it
    }
  }

  @override
  Future<void> write(StoredSession session) =>
      _secrets.writeItem(key, session.encode());

  @override
  Future<void> clear() => _secrets.deleteItem(key);
}
