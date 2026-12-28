import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/models.dart';
import 'collection_diff.dart';
import 'json_store.dart';
import 'secret_fields.dart' as secret_fields;

/// A saved copy of one collection at a point in time.
class HistorySnapshot {
  const HistorySnapshot({
    required this.time,
    required this.hash,
    required this.summary,
    required this.json,
  });

  /// When the collection was in this state.
  final DateTime time;

  /// MD5 of [json]; two snapshots with the same hash are the same state.
  final String hash;

  /// What changed since the snapshot before this one, e.g. `2 requests
  /// added, 1 request changed`.
  final String summary;

  /// The collection as JSON text, without its secrets (issue #61). Kept as
  /// text so the snapshots of an open history stay cheap in memory and are
  /// only parsed when compared or restored.
  final String json;

  /// A fresh copy of the collection as it was. Snapshots keep no secrets;
  /// [secretsFrom] (the collection as it is now) lends its own wherever the
  /// snapshot has the same field, so a restore keeps working credentials.
  CollectionModel toCollection({CollectionModel? secretsFrom}) {
    final j = jsonDecode(json) as Map<String, dynamic>;
    if (secretsFrom != null) {
      secret_fields.fillCollection(
        j,
        secret_fields.collectionSecrets(secretsFrom.toJson()),
      );
    }
    return CollectionModel.fromJson(j);
  }

  /// This snapshot with any secrets an older version kept in it removed,
  /// and its hash to match.
  HistorySnapshot withoutSecrets() {
    final text = jsonEncode(
      secret_fields.withoutSecrets(jsonDecode(json) as Map<String, dynamic>),
    );
    return HistorySnapshot(
      time: time,
      hash: CollectionHistory._hash(text),
      summary: summary,
      json: text,
    );
  }

  Map<String, dynamic> toJson() => {
    't': time.millisecondsSinceEpoch,
    'h': hash,
    's': summary,
    'c': json,
  };

  static HistorySnapshot? fromJson(Object? j) {
    if (j is! Map<String, dynamic>) return null;
    final t = j['t'];
    final h = j['h'];
    final c = j['c'];
    if (t is! num || h is! String || c is! String) return null;
    return HistorySnapshot(
      time: DateTime.fromMillisecondsSinceEpoch(t.toInt()),
      hash: h,
      summary: j['s'] as String? ?? '',
      json: c,
    );
  }
}

class _Pending {
  _Pending(this.json, this.hash, this.time);
  final String json;
  final String hash;
  final DateTime time;
}

class _Track {
  /// Hash of the newest state [CollectionHistory.record] has seen, so an
  /// unchanged collection costs one hash and no I/O.
  String? seenHash;

  /// Whether [lastHash] and [lastTime] say what the file holds: true once
  /// it was read or written in this session.
  bool known = false;

  /// Hash and time of the newest snapshot in the file; null when it has
  /// none. The snapshots themselves are not kept: each is a full copy of
  /// the collection, so they are read when needed and let go again.
  String? lastHash;
  DateTime? lastTime;

  /// Without a store there is no file: the snapshots live here instead.
  List<HistorySnapshot>? memory;

  /// The latest state, waiting for the throttle to allow a snapshot.
  _Pending? pending;

  /// Work on this collection runs in order, one step at a time.
  Future<void> chain = Future.value();
}

/// Local snapshots of collections as they change (issue #35).
///
/// [record] is called after every save. It snapshots a collection only
/// when its JSON really changed, at most once per [minInterval]; a change
/// that arrives sooner waits as the collection's "latest" and is written
/// by the next [record] the throttle allows, or by [flush]. At most
/// [maxSnapshots] are kept per collection, and no more than [maxBytes] of
/// them, in `history-<id>.json`. A file is read only when its collection
/// changed or the history dialog opens it, and its snapshots are not kept
/// in memory afterwards.
///
/// There is no timer, so a change that is still waiting when the app quits
/// is not written; call [flush] when the app is paused or closing to keep
/// it.
class CollectionHistory {
  CollectionHistory([this._store]);

  final JsonStore? _store;

  /// The time source. Tests replace it.
  DateTime Function() clock = DateTime.now;

  /// The least time between two automatic snapshots of one collection.
  Duration minInterval = const Duration(seconds: 60);

  /// Older snapshots are dropped beyond this many.
  int maxSnapshots = 50;

  /// Older snapshots are also dropped while a collection's snapshots hold
  /// more JSON text than this, so the history of a large collection stays
  /// a bounded file. The newest snapshot is always kept.
  int maxBytes = 20 * 1024 * 1024;

  /// Collection id → newest snapshot hash.
  static const indexFile = 'history-index.json';

  /// The `v` of snapshot files. 2: snapshots leave out secrets (#61).
  static const formatVersion = 2;

  final Map<String, _Track> _tracks = {};

  /// Collection id → hash of its newest written snapshot. Lets a restart
  /// tell that a collection is unchanged without reading its file.
  Map<String, String>? _index;
  Future<void>? _indexLoad;

  /// The file holding [collectionId]'s snapshots. Ids are normally UUIDs;
  /// anything else (from an imported file) is made safe for a file name.
  static String fileName(String collectionId) {
    final safe = collectionId.replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
    final name = safe == collectionId
        ? safe
        : '$safe-${_hash(collectionId).substring(0, 8)}';
    return 'history-$name.json';
  }

  static String _hash(String s) => md5.convert(utf8.encode(s)).toString();

  /// What a snapshot of [c] keeps: its JSON without secrets, so neither
  /// the files nor their hashes give a credential away, and a refreshed
  /// token is no new state.
  static String _snapshotJson(CollectionModel c) =>
      jsonEncode(secret_fields.withoutSecrets(c.toJson()));

  /// The hash a snapshot of [c] would have right now; equal to a
  /// [HistorySnapshot.hash] when [c] is in that snapshot's state.
  static String hashOf(CollectionModel c) => _hash(_snapshotJson(c));

  /// Called after collections are saved; takes throttled snapshots.
  void record(List<CollectionModel> collections) {
    final now = clock();
    for (final c in collections) {
      final json = _snapshotJson(c);
      final hash = _hash(json);
      final t = _tracks.putIfAbsent(c.id, _Track.new);
      if (t.seenHash == hash) {
        // Unchanged, but a change that had to wait may be allowed now.
        if (t.pending != null) {
          _enqueue(t, () => _writeIfAllowed(c.id, t, now));
        }
        continue;
      }
      t.seenHash = hash;
      _enqueue(t, () => _observe(c.id, t, json, hash, now));
    }
  }

  /// Writes every collection's waiting latest state now, whatever the
  /// throttle says, and completes when all writes are done.
  Future<void> flush() async {
    for (final e in _tracks.entries) {
      final t = e.value;
      _enqueue(t, () async {
        if (t.pending != null) await _commit(e.key, t);
      });
    }
    await idle();
  }

  /// Completes when every queued step has finished.
  Future<void> idle() => Future.wait([for (final t in _tracks.values) t.chain]);

  /// The snapshots of [collectionId], newest first. Read from the file on
  /// every call; the caller holds them only as long as it shows them.
  Future<List<HistorySnapshot>> snapshots(String collectionId) {
    final t = _tracks.putIfAbsent(collectionId, _Track.new);
    final done = Completer<List<HistorySnapshot>>();
    _enqueue(t, () async {
      try {
        final snaps = await _read(collectionId, t);
        done.complete(snaps.reversed.toList());
      } catch (_) {
        done.complete(const []);
      }
    });
    return done.future;
  }

  /// Drops the history of a collection that was deleted: its file, its
  /// place in the index and what is waiting to be written.
  Future<void> forget(String collectionId) {
    final t = _tracks.putIfAbsent(collectionId, _Track.new);
    _enqueue(t, () async {
      t
        ..pending = null
        ..seenHash = null
        ..memory = null
        ..known = false
        ..lastHash = null
        ..lastTime = null;
      final store = _store;
      if (store == null) return;
      if (store is JsonStoreWithDelete) {
        await store.deleteJson(fileName(collectionId));
      }
      await _loadIndex();
      if (_index!.remove(collectionId) != null) {
        await store.writeJson(indexFile, _index!);
      }
    });
    return t.chain;
  }

  /// Snapshots [c] as it is now, ignoring the throttle. Returns the new
  /// snapshot, or the newest one when [c] has not changed since.
  Future<HistorySnapshot?> snapshotNow(CollectionModel c) {
    final json = _snapshotJson(c);
    final hash = _hash(json);
    final now = clock();
    final t = _tracks.putIfAbsent(c.id, _Track.new);
    t.seenHash = hash;
    final done = Completer<HistorySnapshot?>();
    _enqueue(t, () async {
      try {
        final snaps = await _read(c.id, t);
        final last = snaps.isEmpty ? null : snaps.last;
        if (last != null && last.hash == hash) {
          t.pending = null;
          done.complete(last);
          return;
        }
        t.pending = _Pending(json, hash, now);
        await _commit(c.id, t, snaps);
        done.complete(snaps.last);
      } catch (_) {
        done.complete(null);
      }
    });
    return done.future;
  }

  void _enqueue(_Track t, Future<void> Function() step) {
    // History must never break saving, so a failed step is dropped.
    t.chain = t.chain.then((_) async {
      try {
        await step();
      } catch (_) {}
    });
  }

  Future<void> _loadIndex() => _indexLoad ??= () async {
    final raw = await _store?.readJson(indexFile);
    _index = {
      if (raw is Map<String, dynamic>)
        for (final e in raw.entries)
          if (e.value is String) e.key: e.value as String,
    };
  }();

  /// The snapshots in [id]'s file, oldest first, as a list of the
  /// caller's own. Notes the newest one's hash and time on [t].
  Future<List<HistorySnapshot>> _read(String id, _Track t) async {
    final store = _store;
    final List<HistorySnapshot> snaps;
    if (store == null) {
      snaps = [...?t.memory];
    } else {
      final raw = await store.readJson(fileName(id));
      final list = raw is Map<String, dynamic> ? raw['snapshots'] : null;
      // A file from before snapshots left out secrets is normally brought
      // up to date once, at start. One that turns up later (written by an
      // older version since) loses its secrets here, before it is shown
      // or written again.
      final old = raw is Map && raw['v'] != formatVersion;
      snaps = [
        if (list is List<dynamic>)
          for (final e in list)
            if (HistorySnapshot.fromJson(e) case final s?)
              ?(old ? _withoutSecrets(s) : s),
      ];
    }
    t
      ..known = true
      ..lastHash = snaps.isEmpty ? null : snaps.last.hash
      ..lastTime = snaps.isEmpty ? null : snaps.last.time;
    return snaps;
  }

  Future<void> _observe(
    String id,
    _Track t,
    String json,
    String hash,
    DateTime now,
  ) async {
    await _loadIndex();
    List<HistorySnapshot>? snaps;
    if (!t.known) {
      // Same as the newest snapshot on disk: nothing to read or write.
      if (_index![id] == hash) return;
      snaps = await _read(id, t);
    }
    if (t.lastHash == hash) {
      t.pending = null;
      return;
    }
    t.pending = _Pending(json, hash, now);
    await _writeIfAllowed(id, t, now, snaps);
  }

  /// [snaps] is the file's content when the caller has just read it.
  Future<void> _writeIfAllowed(
    String id,
    _Track t,
    DateTime now, [
    List<HistorySnapshot>? snaps,
  ]) async {
    if (t.pending == null || !t.known) return;
    final last = t.lastTime;
    if (last == null || now.difference(last) >= minInterval) {
      await _commit(id, t, snaps);
    }
  }

  /// Turns the waiting latest state into a snapshot and saves the file:
  /// [snaps] (what the file holds, read now when not given) plus the new
  /// one. The format keeps every snapshot in one JSON document, so the
  /// file is rewritten whole; only this call holds its content.
  Future<void> _commit(
    String id,
    _Track t, [
    List<HistorySnapshot>? snaps,
  ]) async {
    final p = t.pending;
    if (p == null) return;
    snaps ??= await _read(id, t);
    t.pending = null;
    final prev = snaps.isEmpty ? null : snaps.last;
    snaps.add(
      HistorySnapshot(
        time: p.time,
        hash: p.hash,
        summary: _summarize(prev, p.json),
        json: p.json,
      ),
    );
    _trim(snaps);
    final store = _store;
    if (store == null) {
      t.memory = snaps;
    } else {
      try {
        await store.writeJson(fileName(id), {
          'v': formatVersion,
          'snapshots': [for (final s in snaps) s.toJson()],
        });
      } catch (_) {
        // Not written: it waits again, and the next record retries.
        t.pending ??= p;
        rethrow;
      }
    }
    t
      ..lastHash = p.hash
      ..lastTime = p.time;
    if (store == null) return;
    await _loadIndex();
    _index![id] = p.hash;
    await store.writeJson(indexFile, _index!);
  }

  /// [s] without secrets, or null when its JSON cannot be read.
  static HistorySnapshot? _withoutSecrets(HistorySnapshot s) {
    try {
      return s.withoutSecrets();
    } catch (_) {
      return null;
    }
  }

  /// Drops the oldest of [snaps] beyond [maxSnapshots] and [maxBytes].
  void _trim(List<HistorySnapshot> snaps) {
    var drop = snaps.length > maxSnapshots ? snaps.length - maxSnapshots : 0;
    var size = 0;
    for (var i = drop; i < snaps.length; i++) {
      size += snaps[i].json.length;
    }
    while (size > maxBytes && drop < snaps.length - 1) {
      size -= snaps[drop++].json.length;
    }
    if (drop > 0) snaps.removeRange(0, drop);
  }

  static String _summarize(HistorySnapshot? prev, String json) {
    try {
      final now = CollectionModel.fromJson(
        jsonDecode(json) as Map<String, dynamic>,
      );
      if (prev == null) {
        final n = now.requests.length;
        return 'Initial snapshot ($n request${n == 1 ? '' : 's'})';
      }
      return diffCollections(prev.toCollection(), now).summary;
    } catch (_) {
      return 'Changed';
    }
  }
}
