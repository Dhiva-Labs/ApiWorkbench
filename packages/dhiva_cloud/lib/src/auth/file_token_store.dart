import 'dart:io';

import '../io/private_file.dart';
import 'token_store.dart';

/// A [TokenStore] in one JSON file, for command-line tools and tests.
///
/// **This is not a keychain.** The tokens are written in plain text. On
/// Linux, macOS, Android and iOS only the owner can read them, during a
/// write as well as after it: each write happens in a folder only the owner
/// can open and is then renamed into place. On Windows the file relies on
/// the folder's inherited permissions. A desktop or mobile app should
/// implement [TokenStore] over the platform's secure storage instead.
class FileTokenStore implements TokenStore {
  /// Creates a store that keeps the session in [file].
  FileTokenStore(this.file);

  /// Where the session is written.
  final File file;

  final _queue = SerialQueue();

  @override
  Future<StoredSession?> read() => _queue.run(() async {
    if (!await file.exists()) return null;
    try {
      return StoredSession.decode(await file.readAsString());
    } on FormatException {
      // A file that is not a session is no session; signing in replaces it.
      return null;
    }
  });

  @override
  Future<void> write(StoredSession session) =>
      _queue.run(() => writePrivateFile(file, session.encode()));

  @override
  Future<void> clear() => _queue.run(() async {
    if (await file.exists()) await file.delete();
  });
}
