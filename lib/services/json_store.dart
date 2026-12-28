/// Named JSON documents in the app's data folder. Services persist through
/// this so they stay free of Flutter (the CLI uses them too).
abstract interface class JsonStore {
  /// The decoded document, or null when it doesn't exist or is corrupt.
  Future<Object?> readJson(String name);

  /// Atomically replaces the document. Writes to one name are serialized.
  Future<void> writeJson(String name, Object data);
}

/// A [JsonStore] whose documents can also be removed.
abstract interface class JsonStoreWithDelete implements JsonStore {
  /// Removes the document; nothing happens when it does not exist. Runs
  /// after the writes to that name already under way.
  Future<void> deleteJson(String name);
}
