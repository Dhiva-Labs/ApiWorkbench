import 'dart:convert';
import 'dart:io';

import '../io/private_file.dart';
import 'document.dart';
import 'sync_state_store.dart';

/// A [SyncStateStore] in one JSON file: the sidecar next to the app's own
/// files that records what was last synced.
///
/// Every write replaces the file atomically (a temporary file renamed over
/// it), so a crash leaves the previous state or the new one. The file
/// holds revisions, hashes and cursors, never content. One process should
/// use a given file at a time; the state is cached after the first read.
class FileSyncStateStore implements SyncStateStore {
  /// Creates a store that keeps its state in [file].
  FileSyncStateStore(this.file);

  /// Where the state is written.
  final File file;

  final _queue = SerialQueue();
  Map<String, _Workspace>? _cache;

  Future<Map<String, _Workspace>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;
    final loaded = <String, _Workspace>{};
    if (await file.exists()) {
      try {
        final Object? json = jsonDecode(await file.readAsString());
        final workspaces = json is Map ? json['workspaces'] : null;
        if (workspaces is Map) {
          for (final entry in workspaces.entries) {
            loaded[entry.key as String] = _Workspace.fromJson(entry.value);
          }
        }
      } on FormatException {
        // An unreadable sidecar is treated as empty: the next sync pulls
        // everything again, identical documents match by hash, and any
        // that differ come up as conflicts. No content is lost; at worst
        // a document deleted here since the last sync comes back.
      } on TypeError {
        // Same as above: a file in some other shape.
      }
    }
    return _cache = loaded;
  }

  @override
  Future<WorkspaceSyncState> read(String workspaceId) => _queue.run(() async {
    final ws = (await _load())[workspaceId];
    if (ws == null) return const WorkspaceSyncState();
    return WorkspaceSyncState(
      cursor: ws.cursor,
      docs: Map.unmodifiable(ws.docs),
    );
  });

  @override
  Future<void> write(
    String workspaceId, {
    Map<DocKey, DocSyncRecord?> docs = const {},
    String? cursor,
  }) => _queue.run(() async {
    final all = await _load();
    final current = all[workspaceId] ?? _Workspace(null, {});
    // Build the next state on a copy, so a failed disk write leaves the
    // cache agreeing with the file.
    final next = _Workspace(cursor ?? current.cursor, {...current.docs});
    applySyncStateWrite(next.docs, docs);
    final updated = {...all, workspaceId: next};
    await writePrivateFile(file, _encode(updated));
    _cache = updated;
  });

  @override
  Future<void> clear() => _queue.run(() async {
    if (await file.exists()) await file.delete();
    _cache = {};
  });

  static String _encode(Map<String, _Workspace> all) => jsonEncode({
    'version': 1,
    'workspaces': {
      for (final entry in all.entries) entry.key: entry.value.toJson(),
    },
  });
}

class _Workspace {
  _Workspace(this.cursor, this.docs);

  factory _Workspace.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('Bad workspace state.');
    final docs = <DocKey, DocSyncRecord>{};
    final rawDocs = json['docs'];
    if (rawDocs is Map) {
      for (final entry in rawDocs.entries) {
        docs[DocKey.parse(entry.key as String)] = DocSyncRecord.fromJson(
          entry.value,
        );
      }
    }
    return _Workspace(json['cursor'] as String?, docs);
  }

  final String? cursor;
  final Map<DocKey, DocSyncRecord> docs;

  Map<String, Object?> toJson() => {
    'cursor': cursor,
    'docs': {
      for (final entry in docs.entries)
        entry.key.toString(): entry.value.toJson(),
    },
  };
}
