import '../errors.dart';
import 'canonical_json.dart';
import 'conflict.dart';
import 'document.dart';
import 'local_doc_store.dart';
import 'sync_api.dart';
import 'sync_report.dart';
import 'sync_state_store.dart';

/// How many times one document's conflict is decided in one sync before it
/// is left for the next. Each round needs another writer to have got in
/// between, so this bounds work, not correctness.
const _maxRounds = 3;

/// Titles longer than this are refused by the server; they are only labels
/// for the dashboard, so the engine shortens them rather than fail.
const _maxTitle = 200;

/// One run of "How a client syncs" (`docs/api/sync.md`): pull, then push.
///
/// Why this never loses local work and always converges, step by step:
///
/// - A document's record is written only after the local store or the
///   server has accepted the change it describes, and a page's cursor only
///   after every item on it has been settled. A crash between two writes
///   therefore leaves a record that is older than reality, never newer, and
///   the next run redoes the step: a pulled change whose record was not
///   saved is seen again and found identical by hash; a push whose answer
///   was lost is retried, and the server's hash-first rule accepts it.
/// - Local content is replaced or removed only if it still hashes to what
///   was recorded at the last sync, checked again immediately before. An
///   edit in between leaves the document alone; the push that follows then
///   gets a `409` and the edit is handled as a conflict.
/// - A conflict is acted on only through writes that are themselves safe
///   to repeat, and the copy kept by [ConflictResolution.keepBoth] gets an
///   id derived from the conflict, so repeating it overwrites the same copy.
class SyncPass {
  /// Creates a pass. [checkSession] throws when the session that started
  /// the pass has ended; it is called before every write.
  SyncPass({
    required this.api,
    required this.workspaceId,
    required this.kinds,
    required this.store,
    required this.state,
    required this.resolver,
    required this.duplicate,
    required this.checkSession,
    this.pageSize,
  });

  /// The server.
  final SyncApi api;

  /// The workspace being synced.
  final String workspaceId;

  /// The document kinds this engine syncs.
  final Set<String> kinds;

  /// The app's documents.
  final LocalDocStore store;

  /// Where revisions, hashes and the cursor are kept.
  final SyncStateStore state;

  /// Decides conflicts.
  final ConflictResolver resolver;

  /// Makes the copy for [ConflictResolution.keepBoth].
  final DuplicateDoc duplicate;

  /// Throws if the session ended since the pass began.
  final void Function() checkSession;

  /// Change-feed page size; the server's default when null.
  final int? pageSize;

  /// What this pass did so far.
  final report = SyncReportBuilder();

  final _records = <DocKey, DocSyncRecord>{};
  String? _cursor;

  /// Copies made by [ConflictResolution.keepBoth] during the push, which
  /// the push then uploads too.
  final _copiesToPush = <DocKey>{};

  /// Runs the pass. Throws the typed error that stopped it, if one did;
  /// whatever was settled before that stays recorded.
  Future<SyncReport> run() async {
    final saved = await _stateCall(() => state.read(workspaceId));
    _records.addAll(saved.docs);
    _cursor = saved.cursor;
    await _pull();
    await _push();
    return report.build();
  }

  // ---------------------------------------------------------------- pull

  Future<void> _pull() async {
    var restarted = false;
    while (true) {
      final ChangesPage page;
      try {
        page = await api.changes(
          workspaceId,
          since: _cursor,
          kinds: kinds,
          limit: pageSize,
        );
      } on ApiException catch (e) {
        // `400` means the server does not know the cursor (a restored
        // database, say). Reading the feed from the start is safe:
        // documents already in step match by revision or hash.
        if (e.status != 400 || _cursor == null || restarted) rethrow;
        restarted = true;
        _cursor = null;
        continue;
      }
      final items = [
        for (final item in page.items)
          if (kinds.contains(item.kind)) item,
      ];
      if (items.isNotEmpty) {
        final local = await _snapshot();
        for (final remote in items) {
          await _applyPulled(remote, local);
        }
      }
      // A server that says "more" without moving on would keep us here.
      final stuck = page.hasMore && page.cursor == _cursor;
      if (page.cursor != _cursor) {
        checkSession();
        await _stateCall(() => state.write(workspaceId, cursor: page.cursor));
        _cursor = page.cursor;
      }
      if (!page.hasMore || stuck) return;
    }
  }

  /// The app's selection by key. Duplicates and foreign kinds are reported
  /// by the push; here the first one wins.
  Future<Map<DocKey, LocalDoc>> _snapshot() async {
    final docs = await _localCall('list documents', store.list);
    final byKey = <DocKey, LocalDoc>{};
    for (final doc in docs) {
      if (kinds.contains(doc.kind)) byKey.putIfAbsent(doc.key, () => doc);
    }
    return byKey;
  }

  Future<void> _applyPulled(
    RemoteDoc remote,
    Map<DocKey, LocalDoc> snapshot,
  ) async {
    final key = remote.key;
    final stored = _records[key];
    final record = (stored != null && stored.hasSynced) ? stored : null;
    // Our own write coming back, or a page seen again after a crash.
    if (record != null && remote.rev <= record.rev) return;
    final pending = stored?.pendingHash;
    if (pending != null && !remote.deleted && remote.contentHash == pending) {
      // A write of ours whose answer never arrived: the server holds what
      // was sent, so that is the common base now. Anything edited here
      // since goes up with the push.
      await _remember(
        key,
        DocSyncRecord(rev: remote.rev, contentHash: pending),
      );
      return;
    }
    if (!remote.deleted && remote.content == null) {
      try {
        remote = await api.get(workspaceId, key);
      } on ApiException catch (e) {
        if (!_perDocument(e)) rethrow;
        report.errors.add(DocSyncError(key, e));
        return;
      }
    }
    final local = snapshot[key];

    if (local == null) {
      final onDevice = await _localCall(
        'check a document',
        () => store.exists(key),
      );
      if (record == null) {
        // Not selected here but present: the person's own, unsynced copy.
        if (remote.deleted || onDevice) return;
        await _writeFromServer(remote, snapshot);
        return;
      }
      if (onDevice) {
        // The person stopped syncing it here. The server copy stays.
        await _remember(key, null);
      } else if (remote.deleted) {
        await _remember(key, null);
      } else {
        await _decide(
          SyncConflict(
            reason: ConflictReason.deletedLocally,
            local: null,
            server: remote,
            lastSynced: record,
          ),
          snapshot,
        );
      }
      return;
    }

    final String localHash;
    try {
      localHash = contentHash(local.content);
    } on Object {
      // Reported by the push; nothing here is touched meanwhile.
      return;
    }
    if (remote.deleted) {
      // Never synced from here: the push writes it over the tombstone.
      if (record == null) return;
      if (localHash == record.contentHash) {
        await _removeLocal(key, localHash, snapshot);
      } else {
        await _decide(
          SyncConflict(
            reason: ConflictReason.deletedOnServer,
            local: local,
            server: remote,
            lastSynced: record,
          ),
          snapshot,
        );
      }
      return;
    }
    if (localHash == remote.contentHash) {
      await _remember(
        key,
        DocSyncRecord(rev: remote.rev, contentHash: localHash),
      );
      return;
    }
    if (record != null && localHash == record.contentHash) {
      await _replaceLocal(remote, localHash, snapshot);
      return;
    }
    await _decide(
      SyncConflict(
        reason: record == null
            ? ConflictReason.alreadyExists
            : ConflictReason.bothChanged,
        local: local,
        server: remote,
        lastSynced: record,
      ),
      snapshot,
    );
  }

  /// Whether the local copy of [key] still hashes to [expected] (null: is
  /// still absent from the selection). Read fresh, right before acting.
  Future<bool> _stillLocal(DocKey key, String? expected) async {
    final now = await _localCall('read a document', () => store.read(key));
    return (now == null ? null : contentHash(now.content)) == expected;
  }

  Future<void> _replaceLocal(
    RemoteDoc remote,
    String expectedHash,
    Map<DocKey, LocalDoc> snapshot,
  ) async {
    // Edited a moment ago: leave it. The push sends it with the old base
    // revision, gets a 409, and the conflict is decided there.
    if (!await _stillLocal(remote.key, expectedHash)) return;
    await _writeFromServer(remote, snapshot);
  }

  Future<void> _writeFromServer(
    RemoteDoc remote,
    Map<DocKey, LocalDoc> snapshot,
  ) async {
    final key = remote.key;
    checkSession();
    final LocalDoc written;
    try {
      written = await _localCall(
        'store a document',
        () => store.write(remote.toLocal()),
      );
    } on DocumentRejectedException catch (e) {
      // One unusable document must not stop every sync after it. Its
      // record is left alone, so a local copy (if any) still pushes from
      // the revision it had, and a newer server copy is tried again.
      report.errors.add(DocSyncError(key, e));
      return;
    }
    snapshot[key] = written;
    // The hash of what the store says it now holds, so a store that
    // reshapes JSON on the way in is not mistaken for a local edit.
    await _remember(
      key,
      DocSyncRecord(rev: remote.rev, contentHash: contentHash(written.content)),
    );
    report.pulled.add(key);
  }

  Future<void> _removeLocal(
    DocKey key,
    String expectedHash,
    Map<DocKey, LocalDoc> snapshot,
  ) async {
    if (!await _stillLocal(key, expectedHash)) return;
    checkSession();
    await _localCall('remove a document', () => store.remove(key));
    snapshot.remove(key);
    await _remember(key, null);
    report.deletedLocally.add(key);
  }

  // ---------------------------------------------------------------- push

  Future<void> _push() async {
    final docs = await _localCall('list documents', store.list);
    final seen = <DocKey>{};
    for (final doc in docs) {
      final key = doc.key;
      if (!kinds.contains(doc.kind)) {
        report.errors.add(
          DocSyncError(
            key,
            InvalidDocException('This engine does not sync ${doc.kind}.'),
          ),
        );
        continue;
      }
      if (!seen.add(key)) {
        report.errors.add(
          DocSyncError(
            key,
            const InvalidDocException('Two documents have this kind and id.'),
          ),
        );
        continue;
      }
      await _pushChanged(doc);
    }
    for (final key in _records.keys.toList()) {
      if (seen.contains(key) || !kinds.contains(key.kind)) continue;
      if (!_records.containsKey(key)) continue;
      await _pushRemoval(key);
    }
    // Copies made while deciding conflicts above.
    while (_copiesToPush.isNotEmpty) {
      final key = _copiesToPush.first;
      _copiesToPush.remove(key);
      final copy = await _localCall('read a document', () => store.read(key));
      if (copy != null && seen.add(key)) await _pushChanged(copy);
    }
  }

  Future<void> _pushChanged(LocalDoc doc) async {
    final key = doc.key;
    if (!key.hasValidId) {
      report.errors.add(
        DocSyncError(
          key,
          const InvalidDocException(
            'Ids are 1 to 128 characters of A-Z a-z 0-9 . _ -',
          ),
        ),
      );
      return;
    }
    final String hash;
    try {
      hash = contentHash(doc.content);
    } on Object catch (e) {
      report.errors.add(
        DocSyncError(key, InvalidDocException('The content is not JSON: $e')),
      );
      return;
    }
    final stored = _records[key];
    final record = (stored != null && stored.hasSynced) ? stored : null;
    if (record != null && record.contentHash == hash) return;
    await _put(doc, hash, record?.rev, record, 0);
  }

  /// Writes [doc] on top of [baseRev]. A `409` becomes a pulled change.
  Future<void> _put(
    LocalDoc doc,
    String hash,
    int? baseRev,
    DocSyncRecord? record,
    int round,
  ) async {
    final key = doc.key;
    final stored = _records[key];
    final earlier = stored?.pendingHash;
    // Noted before sending, so a lost answer is recognised later.
    await _remember(
      key,
      DocSyncRecord(
        rev: stored?.rev ?? 0,
        contentHash: stored?.contentHash ?? '',
        pendingHash: hash,
      ),
    );
    final RemoteDoc current;
    try {
      checkSession();
      final result = await api.put(
        workspaceId,
        _forUpload(doc),
        baseRev: baseRev,
        contentHash: hash,
      );
      await _remember(
        key,
        DocSyncRecord(rev: result.doc.rev, contentHash: hash),
      );
      report.pushed.add(key);
      return;
    } on DocConflictException catch (e) {
      current = e.current;
    } on NotFoundException catch (e) {
      // The server has no such document at all (not even a tombstone),
      // so the recorded revision describes nothing: write it afresh. If
      // that is refused too, the person cannot see it (a restricted
      // project) and it is reported.
      if (baseRev != null && round < _maxRounds) {
        await _put(doc, hash, null, null, round + 1);
      } else {
        report.errors.add(DocSyncError(key, e));
      }
      return;
    } on ApiException catch (e) {
      if (!_perDocument(e)) rethrow;
      report.errors.add(DocSyncError(key, e));
      return;
    }

    if (!current.deleted && current.contentHash == hash) {
      await _remember(key, DocSyncRecord(rev: current.rev, contentHash: hash));
      return;
    }
    if (round >= _maxRounds) {
      report.errors.add(
        DocSyncError(
          key,
          const InvalidDocException(
            'The document kept changing on the server; trying again next sync.',
          ),
        ),
      );
      return;
    }
    if (!current.deleted && earlier != null && current.contentHash == earlier) {
      // The server holds an earlier write of ours whose answer was lost.
      final base = DocSyncRecord(rev: current.rev, contentHash: earlier);
      await _remember(key, base);
      await _put(doc, hash, current.rev, base, round + 1);
      return;
    }
    // A tombstone holds no content, so writing over it loses nothing: a
    // document never synced from here simply brings it back.
    if (current.deleted && record == null) {
      await _put(doc, hash, current.rev, record, round + 1);
      return;
    }
    await _decide(
      SyncConflict(
        reason: current.deleted
            ? ConflictReason.deletedOnServer
            : record == null
            ? ConflictReason.alreadyExists
            : ConflictReason.bothChanged,
        local: doc,
        server: current,
        lastSynced: record,
      ),
      {},
      round: round + 1,
    );
  }

  Future<void> _pushRemoval(DocKey key) async {
    final record = _records[key]!;
    // Never synced (only a write that did not get through), or deselected
    // rather than deleted: stop tracking and leave the server alone.
    if (!record.hasSynced ||
        await _localCall('check a document', () => store.exists(key))) {
      await _remember(key, null);
      return;
    }
    await _delete(key, record.rev, record, 0);
  }

  Future<void> _delete(
    DocKey key,
    int baseRev,
    DocSyncRecord? record,
    int round,
  ) async {
    final RemoteDoc current;
    try {
      checkSession();
      await api.delete(workspaceId, key, baseRev: baseRev);
      await _remember(key, null);
      report.deletedOnServer.add(key);
      return;
    } on DocConflictException catch (e) {
      current = e.current;
    } on NotFoundException {
      // Nothing there that this person can see: nothing left to delete.
      await _remember(key, null);
      return;
    } on ApiException catch (e) {
      if (!_perDocument(e)) rethrow;
      report.errors.add(DocSyncError(key, e));
      return;
    }
    if (current.deleted) {
      await _remember(key, null);
      return;
    }
    if (round >= _maxRounds) {
      report.errors.add(
        DocSyncError(
          key,
          const InvalidDocException(
            'The document kept changing on the server; trying again next sync.',
          ),
        ),
      );
      return;
    }
    await _decide(
      SyncConflict(
        reason: ConflictReason.deletedLocally,
        local: null,
        server: current,
        lastSynced: record,
      ),
      {},
      round: round + 1,
    );
  }

  // ----------------------------------------------------------- conflicts

  Future<void> _decide(
    SyncConflict conflict,
    Map<DocKey, LocalDoc> snapshot, {
    int round = 0,
  }) async {
    checkSession();
    final ConflictResolution chosen;
    try {
      chosen = await resolver(conflict);
    } on DhivaCloudException {
      rethrow;
    } on Object catch (e) {
      throw LocalStoreException('The conflict resolver failed.', cause: e);
    }
    checkSession();

    final local = conflict.local;
    final server = conflict.server;
    final key = conflict.key;
    final localHash = local == null ? null : contentHash(local.content);
    // With a deletion on one side there is one version with content, and
    // keeping both means keeping that one.
    final action = switch (chosen) {
      ConflictResolution.keepBoth when local == null =>
        ConflictResolution.takeServer,
      ConflictResolution.keepBoth when server.deleted =>
        ConflictResolution.keepLocal,
      _ => chosen,
    };

    DocKey? copyKey;
    switch (action) {
      case ConflictResolution.takeServer:
        if (!await _stillLocal(key, localHash)) return;
        if (server.deleted) {
          if (local != null) {
            await _localCall('remove a document', () => store.remove(key));
            snapshot.remove(key);
            report.deletedLocally.add(key);
          }
          await _remember(key, null);
        } else {
          await _writeFromServer(server, snapshot);
        }
      case ConflictResolution.keepLocal:
        if (local == null) {
          if (server.deleted) {
            await _remember(key, null);
          } else {
            await _delete(key, server.rev, conflict.lastSynced, round);
          }
        } else {
          await _put(local, localHash!, server.rev, conflict.lastSynced, round);
        }
      case ConflictResolution.keepBoth:
        copyKey = await _keepBoth(local!, localHash!, server, snapshot);
        if (copyKey == null) return;
    }
    report.conflicts.add(
      ResolvedConflict(
        key: key,
        reason: conflict.reason,
        resolution: chosen,
        copy: copyKey,
      ),
    );
  }

  /// Stores the copy first and only then replaces the original, so a crash
  /// in between leaves the edit in place and the conflict to come up again,
  /// when the copy lands on the same derived id.
  Future<DocKey?> _keepBoth(
    LocalDoc local,
    String localHash,
    RemoteDoc server,
    Map<DocKey, LocalDoc> snapshot,
  ) async {
    final key = local.key;
    final newId = conflictCopyId(key, localHash, server.rev);
    final LocalDoc copy;
    try {
      copy = await duplicate(local, newId);
    } on Object catch (e) {
      throw LocalStoreException(
        'Copying a conflicting document failed.',
        cause: e,
      );
    }
    if (copy.kind != local.kind ||
        copy.id == local.id ||
        !copy.key.hasValidId) {
      report.errors.add(
        DocSyncError(
          key,
          const InvalidDocException(
            'The conflict copy must have the same kind and a new, valid id.',
          ),
        ),
      );
      return null;
    }
    if (!await _stillLocal(key, localHash)) return null;
    checkSession();
    final written = await _localCall(
      'store a document',
      () => store.write(copy),
    );
    snapshot[written.key] = written;
    _copiesToPush.add(written.key);
    await _writeFromServer(server, snapshot);
    return written.key;
  }

  // -------------------------------------------------------------- helpers

  /// Errors about one document; the rest of the sync goes on. Anything
  /// else (no session, no network, rate limit, role, server failure) ends
  /// the sync.
  ///
  /// `503 busy` (a document that keeps changing under the write), `402`
  /// (the plan's document limit), `413` (content too large), `422`, `404`
  /// and `403` (no editor access to the project a document is filed under)
  /// concern one document and are tried again next sync. A missing scope
  /// concerns every document.
  static bool _perDocument(ApiException e) {
    if (e is ServerException) return e.code == 'busy';
    return !(e is UnauthorizedException ||
        e is RateLimitedException ||
        e is InsufficientScopeException ||
        e is ConflictException);
  }

  static LocalDoc _forUpload(LocalDoc doc) {
    final runes = doc.title.runes;
    if (runes.length <= _maxTitle) return doc;
    return LocalDoc(
      kind: doc.kind,
      id: doc.id,
      title: String.fromCharCodes(runes.take(_maxTitle)),
      projectId: doc.projectId,
      content: doc.content,
    );
  }

  Future<void> _remember(DocKey key, DocSyncRecord? record) async {
    checkSession();
    await _stateCall(() => state.write(workspaceId, docs: {key: record}));
    if (record == null) {
      _records.remove(key);
    } else {
      _records[key] = record;
    }
  }

  static Future<T> _localCall<T>(String what, Future<T> Function() call) async {
    try {
      return await call();
    } on DhivaCloudException {
      rethrow;
    } on Object catch (e) {
      throw LocalStoreException('The app could not $what.', cause: e);
    }
  }

  static Future<T> _stateCall<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on DhivaCloudException {
      rethrow;
    } on Object catch (e) {
      throw LocalStoreException('The sync state could not be saved.', cause: e);
    }
  }
}
