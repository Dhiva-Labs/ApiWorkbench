import 'document.dart';

/// What the engine remembers about one document from its last successful
/// sync: the server's revision then, and the hash of the local copy then.
///
/// The hash is of the content as the app's store reported it, which is what
/// later local edits are compared against.
///
/// While a write is on its way the record also notes the hash being sent
/// ([pendingHash]). If the answer is lost and the document is edited again
/// before the next sync, the server's copy then shows up with that hash and
/// is recognised as this device's own write, not mistaken for a conflict.
class DocSyncRecord {
  /// Creates a record.
  const DocSyncRecord({
    required this.rev,
    required this.contentHash,
    this.pendingHash,
  });

  /// Reads what [toJson] wrote. Throws [FormatException] on anything else.
  factory DocSyncRecord.fromJson(Object? json) {
    if (json is Map && json['rev'] is int && json['hash'] is String) {
      final pending = json['pending'];
      return DocSyncRecord(
        rev: json['rev'] as int,
        contentHash: json['hash'] as String,
        pendingHash: pending is String ? pending : null,
      );
    }
    throw const FormatException('Not a document sync record.');
  }

  /// The server's revision at the last successful sync; sent as `base_rev`.
  /// `0` when the document has never synced and only [pendingHash] is
  /// known.
  final int rev;

  /// The local content's hash at the last successful sync. A different hash
  /// now means the document was edited here since. Empty when [rev] is 0.
  final String contentHash;

  /// The hash of a write sent but not yet confirmed, or null.
  final String? pendingHash;

  /// Whether the document has synced at least once.
  bool get hasSynced => rev > 0;

  /// A compact JSON form.
  Map<String, Object?> toJson() => {
    'rev': rev,
    'hash': contentHash,
    if (pendingHash != null) 'pending': pendingHash,
  };

  @override
  bool operator ==(Object other) =>
      other is DocSyncRecord &&
      other.rev == rev &&
      other.contentHash == contentHash &&
      other.pendingHash == pendingHash;

  @override
  int get hashCode => Object.hash(rev, contentHash, pendingHash);

  @override
  String toString() =>
      'DocSyncRecord(rev $rev, $contentHash'
      '${pendingHash == null ? '' : ', sending $pendingHash'})';
}

/// Everything the engine remembers about one workspace: the change-feed
/// cursor and a [DocSyncRecord] per document. Nothing else.
class WorkspaceSyncState {
  /// Creates the state.
  const WorkspaceSyncState({this.cursor, this.docs = const {}});

  /// The cursor of the last change-feed page applied in full, or null
  /// before the first pull.
  final String? cursor;

  /// The documents synced so far.
  final Map<DocKey, DocSyncRecord> docs;
}

/// Where the sync engine keeps its [WorkspaceSyncState] between runs.
///
/// The app implements this, or uses [MemorySyncStateStore] or
/// `FileSyncStateStore`. The state holds no document content and no
/// secrets, only revisions, hashes and a cursor.
///
/// The engine writes after every document it settles and saves a page's
/// cursor only after the whole page is applied, so a crash between any two
/// calls leaves a state the next sync converges from. For that to hold,
/// [write] must be durable once its future completes, and the writes of one
/// call must land together or not at all.
abstract interface class SyncStateStore {
  /// The state of [workspaceId]; empty when nothing was stored.
  Future<WorkspaceSyncState> read(String workspaceId);

  /// Changes the state of [workspaceId] in one step: sets each record in
  /// [docs], forgets each key mapped to null, and replaces the cursor when
  /// [cursor] is given.
  Future<void> write(
    String workspaceId, {
    Map<DocKey, DocSyncRecord?> docs = const {},
    String? cursor,
  });

  /// Forgets the state of every workspace. Called on sign-out.
  Future<void> clear();
}

/// A [SyncStateStore] that forgets everything when the process ends. For
/// tests, and for tools that sync once and exit.
class MemorySyncStateStore implements SyncStateStore {
  /// Creates an empty store.
  MemorySyncStateStore();

  final _cursors = <String, String>{};
  final _docs = <String, Map<DocKey, DocSyncRecord>>{};

  @override
  Future<WorkspaceSyncState> read(String workspaceId) async =>
      WorkspaceSyncState(
        cursor: _cursors[workspaceId],
        docs: Map.unmodifiable(_docs[workspaceId] ?? const {}),
      );

  @override
  Future<void> write(
    String workspaceId, {
    Map<DocKey, DocSyncRecord?> docs = const {},
    String? cursor,
  }) async {
    applySyncStateWrite(_docs.putIfAbsent(workspaceId, () => {}), docs);
    if (cursor != null) _cursors[workspaceId] = cursor;
  }

  @override
  Future<void> clear() async {
    _cursors.clear();
    _docs.clear();
  }

  /// Whether nothing at all is stored. Lets a test check sign-out.
  bool get isEmpty =>
      _cursors.isEmpty && _docs.values.every((docs) => docs.isEmpty);
}

/// Applies a [SyncStateStore.write] change to [target]: sets each record
/// and removes each key mapped to null.
void applySyncStateWrite(
  Map<DocKey, DocSyncRecord> target,
  Map<DocKey, DocSyncRecord?> changes,
) {
  for (final entry in changes.entries) {
    final record = entry.value;
    if (record == null) {
      target.remove(entry.key);
    } else {
      target[entry.key] = record;
    }
  }
}
