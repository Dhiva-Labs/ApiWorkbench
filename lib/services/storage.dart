import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier, setEquals;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'file_mode.dart';
import 'json_store.dart';
import 'keychain_backend.dart';
import 'secret_fields.dart';
import 'secret_store.dart';
import 'version_history.dart';

/// How much of a request body an entry of the request history keeps.
const historyBodyLimit = 64 * 1024;

/// What ends a body that was cut for the history, so it shows when the
/// entry is opened again.
const historyBodyNote =
    '\n\n(shortened: History keeps the first 64 KB of a body)';

/// [body] as the request history keeps it: whole up to [historyBodyLimit]
/// characters, else that much and [historyBodyNote]. History holds a
/// hundred requests and is written whole after every send, which a few
/// large bodies would turn into a lot of memory and disk.
String historyBody(String body) {
  if (body.length <= historyBodyLimit) return body;
  var end = historyBodyLimit;
  // Not in the middle of a character made of two code units.
  if ((body.codeUnitAt(end - 1) & 0xFC00) == 0xD800) end--;
  return '${body.substring(0, end)}$historyBodyNote';
}

/// Persists collections, environments and history as JSON files inside the
/// platform's application-support directory. Works on all six platforms.
///
/// Credentials never reach those files (issue #61): they are taken out of
/// every document before it is written and kept by [secrets], in the system
/// keychain or, without one, in an owner-only file. The data folder is
/// owner-only (0700) and every file in it 0600 on Linux, macOS, Android
/// and iOS.
class Storage implements JsonStoreWithDelete {
  /// [overrideDir] puts the data folder elsewhere (tests). Unless a
  /// [keychain] is given as well, its secrets stay in the fallback file, so
  /// tests never reach the real keychain.
  Storage({
    Directory? overrideDir,
    SecretBackend? keychain,
    this.keychainTimeout,
  }) : _override = overrideDir,
       _keychain = keychain ?? (overrideDir == null ? KeychainBackend() : null);

  final Directory? _override; // used by tests to avoid platform channels
  final SecretBackend? _keychain;

  /// Upper bound for each keychain call, for tests; null keeps
  /// [SecretStore]'s defaults.
  final Duration? keychainTimeout;

  /// Where the secrets of every document are kept.
  late final SecretStore secrets = SecretStore(
    this,
    _keychain,
    timeout: keychainTimeout ?? const Duration(seconds: 15),
    openTimeout: keychainTimeout,
    unavailableReason: _keychain == null
        ? 'This data folder keeps its secrets in a file.'
        : null,
  );

  // The folder itself is kept, not a pending future: widget tests start
  // AppState in a fake-async zone, where such a future may never complete
  // for a caller in the real zone.
  Directory? _dir;

  Future<Directory> _base() async {
    if (_dir != null) return _dir!;
    final d = _override ?? await getApplicationSupportDirectory();
    final dir = await Directory(
      '${d.path}/apiworkbench',
    ).create(recursive: true);
    if (_dir == null) _restrict(dir);
    return _dir ??= dir;
  }

  /// The data folder's path, for messages that name it.
  Future<String> folderPath() async => (await _base()).path;

  /// Owner-only access to the data folder and its files, including those
  /// an older version created with the default umask.
  static void _restrict(Directory dir) {
    if (!FileMode.supported) return;
    FileMode.set(dir.path, FileMode.privateDir);
    try {
      for (final e in dir.listSync(followLinks: false)) {
        if (e is File) FileMode.set(e.path, FileMode.privateFile);
      }
    } catch (_) {}
  }

  Future<File> _file(String name) async =>
      File('${(await _base()).path}/$name');

  Future<void>? _opening;

  /// Prepares the data folder and the secret store, and moves secrets out
  /// of files written before they had one. Loading calls it; it never
  /// throws.
  Future<void> open() => _opening ??= () async {
    try {
      final dir = await _base();
      await secrets.open();
      await _scrubVersionHistory(dir);
    } catch (_) {
      // A data folder that cannot be prepared reads as empty, as before.
    }
  }();

  /// The files set aside in this session because they could not be read
  /// or did not hold what they should, by the names they have now (in the
  /// data folder, `<name>.damaged-<time>`). The document then starts
  /// empty; the app can say so and name the file that still has the data.
  final List<String> setAsideFiles = [];

  /// Documents whose damaged file could not be moved aside either. They
  /// are not written in this session, so the file is never replaced.
  final Set<String> _keptDamaged = {};

  @override
  Future<dynamic> readJson(String name) async {
    final File f;
    try {
      f = await _file(name);
      if (!await f.exists()) return null;
    } catch (_) {
      return null;
    }
    try {
      return jsonDecode(await f.readAsString());
    } catch (_) {
      // There, but unreadable or not JSON: start fresh rather than crash,
      // and keep the file, which the next save would otherwise replace.
      await _setAside(name);
      return null;
    }
  }

  /// Renames the damaged file of [name] to `<name>.damaged-<time>` in the
  /// same folder and lists it in [setAsideFiles].
  Future<void> _setAside(String name) async {
    try {
      final f = await _file(name);
      final t = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      final base =
          '$name.damaged-${t.year}${two(t.month)}${two(t.day)}-'
          '${two(t.hour)}${two(t.minute)}${two(t.second)}';
      var target = base;
      for (var n = 2; File('${f.parent.path}/$target').existsSync(); n++) {
        target = '$base-$n';
      }
      await f.rename('${f.parent.path}/$target');
      setAsideFiles.add(target);
    } catch (_) {
      _keptDamaged.add(name);
    }
  }

  /// Why the newest write of a document did not reach the disk (disk full,
  /// a read-only folder, ...), for the app to show; null while every
  /// document's newest write has landed. A failed document clears its
  /// error with its next successful write.
  final ValueNotifier<String?> saveError = ValueNotifier(null);

  /// Document name → why its newest write failed.
  final Map<String, String> _failedWrites = {};

  void _noteWrite(String name, Object? error) {
    _failedWrites.remove(name);
    if (error != null) {
      final why = error is FileSystemException
          ? (error.osError?.message ?? error.message)
          : '$error';
      _failedWrites[name] = 'Could not save $name: $why';
    }
    saveError.value = _failedWrites.isEmpty ? null : _failedWrites.values.last;
  }

  // One write per file at a time: saves fire on every keystroke in some
  // editors, and two concurrent atomic writes would race on the shared
  // .tmp path. While a write runs, only the newest content waiting behind
  // it is kept: older content would be replaced at once anyway, and
  // holding it means several copies of a large workspace in memory.
  final Map<String, _WriteQueue> _queues = {};

  @override
  Future<void> writeJson(String name, Object data) {
    final payload = jsonEncode(data); // snapshot now, write later
    return _enqueue(name, () => _writeText(name, payload));
  }

  @override
  Future<void> deleteJson(String name) => _enqueue(name, () async {
    final f = await _file(name);
    if (await f.exists()) await f.delete();
  });

  Future<void> _enqueue(String name, Future<void> Function() job) {
    final q = _queues.putIfAbsent(name, _WriteQueue.new);
    final done = Completer<void>();
    // A failure is reported through [saveError]; a caller that does not
    // wait for its save must not turn it into an unhandled error.
    done.future.ignore();
    if (q.idle != null) {
      // Takes the place of what was waiting; those callers hear back when
      // this newer content has been written.
      q.waitingDone?.complete(done.future);
      q.waiting = job;
      q.waitingDone = done;
    } else {
      q.idle = Completer<void>();
      unawaited(_drain(name, q, job, done));
    }
    return done.future;
  }

  /// Runs [first], then what came in meanwhile, until nothing is waiting.
  Future<void> _drain(
    String name,
    _WriteQueue q,
    Future<void> Function() first,
    Completer<void> firstDone,
  ) async {
    Future<void> Function()? job = first;
    var done = firstDone;
    while (job != null) {
      try {
        await job();
        _noteWrite(name, null);
        done.complete();
      } catch (e, st) {
        _noteWrite(name, e);
        done.completeError(e, st);
      }
      job = q.waiting;
      done = q.waitingDone ?? done;
      q.waiting = null;
      q.waitingDone = null;
    }
    final idle = q.idle;
    q.idle = null;
    idle?.complete();
  }

  /// Replaces [name] atomically. The temporary file is made owner-only
  /// while still empty, so the content is never readable by others.
  Future<void> _writeText(String name, String payload) async {
    final f = await _file(name);
    if (_keptDamaged.contains(name)) {
      throw FileSystemException(
        'the file on disk is damaged and could not be moved aside, so it '
        'was left as it is',
        f.path,
      );
    }
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsBytes(const []);
    FileMode.set(tmp.path, FileMode.privateFile);
    await tmp.writeAsString(payload, flush: true);
    await tmp.rename(f.path);
  }

  /// Waits for all queued writes to land (used by tests and shutdown paths).
  Future<void> flush() =>
      Future.wait([for (final q in _queues.values) ?q.idle?.future]);

  /// Saves [json] as [name] without its secrets, which go to [secrets]
  /// first. Should the secrets fit nowhere, the document is written with
  /// them, as older versions did, rather than lose them.
  Future<void> _saveDoc(String name, SecretDoc doc, Object json) {
    final copy = deepCopyJson(json)!;
    final found = doc.extract(copy);
    final stripped = jsonEncode(copy); // snapshot now, write later
    return _enqueue(name, () async {
      if (await secrets.put(doc.entry, found)) {
        return _writeText(name, stripped);
      }
      final full = jsonDecode(stripped);
      doc.fill(full, found);
      return _writeText(name, jsonEncode(full));
    });
  }

  /// Reads [name] with its secrets put back. `found` is true when the file
  /// still held secrets of its own.
  Future<(Object?, bool)> _loadDoc(String name, SecretDoc doc) async {
    await open();
    final raw = await readJson(name);
    if (raw == null) return (null, false);
    return (raw as Object, doc.fill(raw, secrets.entry(doc.entry)));
  }

  /// After [_loadDoc]: moves secrets still in the file into the store, and
  /// drops stored ones the document no longer has. The file is rewritten
  /// only once the store has the secrets.
  Future<void> _settle(String name, SecretDoc doc, Object json, bool found) {
    if (!found) {
      final now = doc.extract(deepCopyJson(json));
      final stored = secrets.entry(doc.entry);
      if (now.length == stored.length &&
          now.entries.every((e) => stored[e.key] == e.value)) {
        return Future.value();
      }
    }
    return _saveDoc(name, doc, json);
  }

  /// Loads the document [name] through [parse]. A file that is valid JSON
  /// but not this document (another shape, a field of the wrong type) is
  /// set aside like an unreadable one, and [empty] is returned for it, so
  /// loading never throws and the file is never replaced by a save.
  Future<T> _load<T>(
    String name,
    SecretDoc doc,
    T Function() empty,
    T Function(Object json) parse,
  ) async {
    final (j, found) = await _loadDoc(name, doc);
    if (j == null) return empty();
    final T value;
    try {
      value = parse(j);
    } catch (_) {
      await _setAside(name);
      return empty();
    }
    try {
      await _settle(name, doc, j, found);
    } catch (_) {
      // The write failed ([saveError] says why); what was read still loads.
    }
    return value;
  }

  Future<List<CollectionModel>> loadCollections() => _load(
    'collections.json',
    SecretDoc.collections,
    () => [],
    (j) => (j as List)
        .map((e) => CollectionModel.fromJson(e as Map<String, dynamic>))
        .toList(),
  );

  Future<void> saveCollections(List<CollectionModel> c) => _saveDoc(
    'collections.json',
    SecretDoc.collections,
    c.map((e) => e.toJson()).toList(),
  );

  Future<(List<EnvironmentModel>, String?)> loadEnvironments() => _load(
    'environments.json',
    SecretDoc.environments,
    // NB: must be growable — AppState adds environments to this list.
    () => (<EnvironmentModel>[], null),
    (j) {
      final doc = j as Map<String, dynamic>;
      final envs = (doc['environments'] as List<dynamic>? ?? [])
          .map((e) => EnvironmentModel.fromJson(e as Map<String, dynamic>))
          .toList();
      return (envs, doc['activeId'] as String?);
    },
  );

  Future<void> saveEnvironments(
    List<EnvironmentModel> envs,
    String? activeId,
  ) => _saveDoc('environments.json', SecretDoc.environments, {
    'environments': envs.map((e) => e.toJson()).toList(),
    'activeId': activeId,
  });

  /// Request history keeps no credentials: auth secrets, credential headers
  /// and stored secret values are blanked in what is written, and in files
  /// from older versions when they are read. The entries in memory keep
  /// theirs until the app closes.
  Future<List<HistoryEntry>> loadHistory() async {
    await open();
    const name = 'history.json';
    final Object? j = await readJson(name);
    if (j == null) return [];
    final bool changed;
    final List<HistoryEntry> entries;
    try {
      final list = j as List;
      changed = _scrubHistory(list);
      entries = list
          .map((e) => HistoryEntry.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      // Not a history file: kept under another name, like a damaged one.
      await _setAside(name);
      return [];
    }
    if (changed) {
      try {
        await writeJson(name, j);
      } catch (_) {
        // [saveError] says why; the entries still load.
      }
    }
    return entries;
  }

  /// The JSON text of entries already written, without their credentials.
  /// An entry does not change once made, so a send encodes its own entry
  /// and not the other ninety-nine again.
  Expando<String> _historyText = Expando<String>();

  /// The secret values [_historyText] was blanked of.
  Set<String> _historySecrets = const {};

  Future<void> saveHistory(List<HistoryEntry> h) {
    final known = secrets.allValues;
    if (!setEquals(known, _historySecrets)) {
      // Another value to blank: every entry is looked at again.
      _historyText = Expando<String>();
      _historySecrets = known;
    }
    final entries = [
      for (final e in h)
        _historyText[e] ??= () {
          final j = deepCopyJson(e.toJson()) as Map<String, dynamic>;
          final r = j['request'];
          if (r is Map<String, dynamic>) scrubHistoryRequest(r, known);
          return jsonEncode(j);
        }(),
    ];
    const name = 'history.json';
    final text = '[${entries.join(',')}]'; // snapshot now, write later
    return _enqueue(name, () => _writeText(name, text));
  }

  bool _scrubHistory(List<dynamic> entries) {
    final known = secrets.allValues;
    var changed = false;
    for (final e in entries) {
      final r = e is Map ? e['request'] : null;
      if (r is Map<String, dynamic> && scrubHistoryRequest(r, known)) {
        changed = true;
      }
    }
    return changed;
  }

  Future<AppSettings> loadSettings() => _load(
    'settings.json',
    SecretDoc.settings,
    AppSettings.new,
    (j) => AppSettings.fromJson(j as Map<String, dynamic>),
  );

  Future<void> saveSettings(AppSettings s) =>
      _saveDoc('settings.json', SecretDoc.settings, s.toJson());

  Future<List<KV>> loadGlobals() => _load(
    'globals.json',
    SecretDoc.globals,
    () => [],
    (j) =>
        (j as List).map((e) => KV.fromJson(e as Map<String, dynamic>)).toList(),
  );

  Future<void> saveGlobals(List<KV> g) => _saveDoc(
    'globals.json',
    SecretDoc.globals,
    g.map((e) => e.toJson()).toList(),
  );

  /// One-time changes to files in the data folder that are already done:
  /// `{"versionHistory": <format>}`.
  static const migrationsFile = 'migrations.json';

  /// Collection version history files written before snapshots left out
  /// secrets: drops the secrets from every snapshot and rehashes it.
  ///
  /// This reads every history file, so it runs once: [migrationsFile]
  /// records that it is done, and later starts leave the history alone
  /// until it is asked for.
  Future<void> _scrubVersionHistory(Directory dir) async {
    final done = await readJson(migrationsFile);
    if (done is Map &&
        done['versionHistory'] == CollectionHistory.formatVersion) {
      return;
    }
    await _scrubVersionHistoryFiles(dir);
    await writeJson(migrationsFile, {
      'versionHistory': CollectionHistory.formatVersion,
    });
  }

  Future<void> _scrubVersionHistoryFiles(Directory dir) async {
    final names = <String>[];
    try {
      for (final e in dir.listSync(followLinks: false)) {
        final n = p.basename(e.path);
        if (e is File &&
            n.startsWith('history-') &&
            n.endsWith('.json') &&
            n != CollectionHistory.indexFile) {
          names.add(n);
        }
      }
    } catch (_) {
      return;
    }
    final newest = <String, String>{}; // file name → newest snapshot hash
    for (final name in names) {
      final raw = await readJson(name);
      if (raw is! Map || raw['v'] == CollectionHistory.formatVersion) continue;
      final list = raw['snapshots'];
      if (list is! List) continue;
      final snaps = [
        for (final s in list)
          if (HistorySnapshot.fromJson(s) case final snap?)
            snap.withoutSecrets(),
      ];
      await writeJson(name, {
        'v': CollectionHistory.formatVersion,
        'snapshots': [for (final s in snaps) s.toJson()],
      });
      if (snaps.isNotEmpty) newest[name] = snaps.last.hash;
    }
    if (newest.isEmpty) return;
    final index = await readJson(CollectionHistory.indexFile);
    if (index is! Map) return;
    final next = <String, dynamic>{
      for (final e in index.entries) '${e.key}': e.value,
    };
    var changed = false;
    for (final id in next.keys.toList()) {
      final h = newest[CollectionHistory.fileName(id)];
      if (h != null && next[id] != h) {
        next[id] = h;
        changed = true;
      }
    }
    if (changed) await writeJson(CollectionHistory.indexFile, next);
  }
}

/// The writes of one file: at most one running and one waiting.
class _WriteQueue {
  /// Completes when nothing runs or waits any more; null while idle.
  Completer<void>? idle;

  /// The newest write that came in while another was running, and what
  /// tells its callers that it is done.
  Future<void> Function()? waiting;
  Completer<void>? waitingDone;
}
