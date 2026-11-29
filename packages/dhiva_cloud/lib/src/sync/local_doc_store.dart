import 'document.dart';

/// The app's side of sync: its own files, seen as documents.
///
/// The app's files stay the source of truth. The engine never reads them
/// directly; it sees only what this store returns, and **nothing is
/// uploaded that [list] did not hand over**. Which documents those are is
/// the app's decision, made per collection or project by the person.
///
/// Three rules keep work from being lost:
///
/// - [list] returns the whole selection or throws. A partial list (a file
///   that could not be read, skipped) makes the missing documents look
///   deselected or deleted.
/// - [write] stores the document or throws. Quietly dropping it makes it
///   look deleted on this device, and the engine would then delete it for
///   everyone.
/// - Content handed over has secrets already removed.
///
/// Extend this class; [read] has a default that works and can be
/// overridden to be faster.
abstract class LocalDocStore {
  /// Creates the store.
  const LocalDocStore();

  /// Every document currently selected for sync, in any order.
  Future<List<LocalDoc>> list();

  /// Stores a document on this device and returns it **as [list] will
  /// report it from now on**.
  ///
  /// Called with the server's version of a document (new here, or newer
  /// than the unchanged local copy), and with the copy made when a
  /// conflict keeps both versions.
  ///
  /// The return value matters when storing changes the JSON: a model that
  /// fills in defaults or drops fields it does not know will read back
  /// differently from what was written. The engine records the hash of
  /// what is returned as "unchanged since sync", so that difference is not
  /// mistaken for an edit and pushed back, which between two app versions
  /// would never end. A store that keeps the JSON verbatim returns [doc].
  Future<LocalDoc> write(LocalDoc doc);

  /// Removes a document that was deleted on the server. Removing one that
  /// is already gone is not an error.
  Future<void> remove(DocKey key);

  /// Whether a document with [key] is still on this device at all,
  /// selected for sync or not.
  ///
  /// The engine asks when a document it has synced is missing from
  /// [list]. `true` means the person only stopped syncing it: the server's
  /// copy is left alone. `false` means they deleted it, and the engine
  /// deletes it on the server too.
  Future<bool> exists(DocKey key);

  /// The document with [key] exactly as [list] would report it now, or
  /// null when it is not selected or not there.
  ///
  /// The engine reads a document immediately before replacing or removing
  /// it, so an edit made a moment ago is seen and treated as a conflict
  /// instead of being overwritten. The default looks through [list];
  /// override it when building the whole list is expensive.
  Future<LocalDoc?> read(DocKey key) async {
    for (final doc in await list()) {
      if (doc.key == key) return doc;
    }
    return null;
  }
}
