import 'package:dhiva_cloud/dhiva_cloud.dart';

/// A [SyncStateStore] that can read a workspace's change feed from the
/// start again without forgetting what has synced: while [rescan] says so
/// for a workspace, its cursor reads as none. The engine then pulls from
/// the beginning, where documents already in step match by revision or
/// hash, and [onRescanned] is told once a new cursor is saved.
///
/// Used when the person turns on items from other devices after sync ran
/// without them: the feed had already gone past those items.
class RescanSyncState implements SyncStateStore {
  RescanSyncState(
    this._inner, {
    required this.rescan,
    required this.onRescanned,
  });

  final SyncStateStore _inner;
  final bool Function(String workspaceId) rescan;
  final Future<void> Function(String workspaceId) onRescanned;

  @override
  Future<WorkspaceSyncState> read(String workspaceId) async {
    final state = await _inner.read(workspaceId);
    if (!rescan(workspaceId)) return state;
    return WorkspaceSyncState(docs: state.docs);
  }

  @override
  Future<void> write(
    String workspaceId, {
    Map<DocKey, DocSyncRecord?> docs = const {},
    String? cursor,
  }) async {
    await _inner.write(workspaceId, docs: docs, cursor: cursor);
    if (cursor != null && rescan(workspaceId)) await onRescanned(workspaceId);
  }

  @override
  Future<void> clear() => _inner.clear();
}
