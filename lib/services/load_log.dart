import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Which response bodies a load run keeps in its log.
enum BodyCapture {
  none('None'),
  failures('Failures only'),
  all('All');

  const BodyCapture(this.label);
  final String label;
}

/// One completed call in a load run.
class LoadLogEntry {
  LoadLogEntry({
    required this.seq,
    required this.offsetMs,
    required this.startedAt,
    required this.vu,
    required this.iteration,
    required this.step,
    required this.name,
    required this.method,
    required this.url,
    required this.status,
    required this.durationMs,
    required this.sizeBytes,
    required this.pass,
    this.error,
    this.contentType,
    this.body,
    this.bodyTruncated = false,
  });

  final int seq;

  /// When the response finished, relative to the run start.
  final int offsetMs;
  final DateTime startedAt;
  final int vu;
  final int iteration;
  final int step;
  final String name;
  final String method;
  final String url;
  final int status;
  final int durationMs;
  final int sizeBytes;
  final bool pass;
  final String? error;
  final String? contentType;
  final String? body;
  final bool bodyTruncated;

  /// This entry with [url] and [error] replaced.
  LoadLogEntry withUrlAndError(String url, String? error) => LoadLogEntry(
    seq: seq,
    offsetMs: offsetMs,
    startedAt: startedAt,
    vu: vu,
    iteration: iteration,
    step: step,
    name: name,
    method: method,
    url: url,
    status: status,
    durationMs: durationMs,
    sizeBytes: sizeBytes,
    pass: pass,
    error: error,
    contentType: contentType,
    body: body,
    bodyTruncated: bodyTruncated,
  );

  Map<String, dynamic> toJson() => {
    'seq': seq,
    'offsetMs': offsetMs,
    'startedAt': startedAt.toIso8601String(),
    'vu': vu,
    'iteration': iteration,
    'step': step,
    'name': name,
    'method': method,
    'url': url,
    'status': status,
    'durationMs': durationMs,
    'sizeBytes': sizeBytes,
    'pass': pass,
    'error': ?error,
    'contentType': ?contentType,
    'body': ?body,
    if (bodyTruncated) 'bodyTruncated': true,
  };

  factory LoadLogEntry.fromJson(Map<String, dynamic> j) => LoadLogEntry(
    seq: j['seq'] as int,
    offsetMs: j['offsetMs'] as int,
    startedAt: DateTime.parse(j['startedAt'] as String),
    vu: j['vu'] as int,
    iteration: j['iteration'] as int,
    step: j['step'] as int,
    name: j['name'] as String,
    method: j['method'] as String,
    url: j['url'] as String,
    status: j['status'] as int,
    durationMs: j['durationMs'] as int,
    sizeBytes: j['sizeBytes'] as int,
    pass: j['pass'] as bool,
    error: j['error'] as String?,
    contentType: j['contentType'] as String?,
    body: j['body'] as String?,
    bodyTruncated: j['bodyTruncated'] as bool? ?? false,
  );
}

/// Streams every call of a run to a JSON-lines file so the full log costs
/// disk, not RAM; only the newest [recentLimit] entries stay in memory for
/// the live view. Saved bodies are capped per response and per run.
class LoadLog {
  LoadLog._(this.file, this._raf, this.capture, this._ownedDir);

  static const recentLimit = 200;
  static const bodyLimitBytes = 64 * 1024;
  static const bodyBudgetBytes = 256 * 1024 * 1024;

  final File file;
  final RandomAccessFile? _raf;

  /// Lines wait here and go to the file a block at a time: one write for a
  /// few hundred lines instead of one each, so a fast run does not queue
  /// lines in memory quicker than they reach the disk.
  BytesBuilder _pending = BytesBuilder(copy: false);
  Future<void>? _writing;
  Object? _writeError;

  /// A block is written once this much has gathered.
  static const blockBytes = 64 * 1024;

  /// Above this much unwritten text, [drained] asks the caller to wait.
  static const backlogBytes = 1024 * 1024;

  /// Bytes accepted but not yet in the file.
  int get unwrittenBytes => _pending.length + _inFlight;
  int _inFlight = 0;

  /// Null while the file keeps up. When the disk is behind, a future that
  /// completes once the waiting lines are written; a load test awaits it
  /// before its next request, so the backlog cannot grow without bound.
  Future<void>? get drained => unwrittenBytes > backlogBytes ? _writing : null;
  final BodyCapture capture;

  /// A directory made for this log alone, removed with it.
  final Directory? _ownedDir;
  final List<LoadLogEntry> recent = [];
  int count = 0;
  int _bodyBytes = 0;

  /// Bodies not kept because the run's body budget was used up.
  int bodiesDropped = 0;
  bool _closed = false;

  /// Opens a new log file in [dir]. With [removeDir] the log owns [dir] (a
  /// private folder made for this run) and deletes it along with the file.
  static Future<LoadLog> create(
    Directory dir,
    BodyCapture capture, {
    bool removeDir = false,
  }) async {
    await dir.create(recursive: true);
    final file = File(
      '${dir.path}${Platform.pathSeparator}'
      // The time alone is not enough: two threads of one run can start in
      // the same clock tick (Windows ticks slowly) and would then share,
      // and truncate, one file.
      'load-${DateTime.now().microsecondsSinceEpoch}-'
      '${Random.secure().nextInt(1 << 32).toRadixString(16)}.jsonl',
    );
    return LoadLog._(
      file,
      await file.open(mode: FileMode.write),
      capture,
      removeDir ? dir : null,
    );
  }

  /// A log that another thread wrote (or is still writing) to [file]: it
  /// can be read, exported and deleted from here, not written.
  ///
  /// A run shared by several threads has one file each; [entries] reads
  /// them as one log, in the order the calls finished.
  factory LoadLog.reader(
    List<File> files,
    BodyCapture capture, {
    bool removeDirs = false,
  }) => LoadLog._(files.first, null, capture, null)
    .._closed = true
    .._files = files
    .._ownedDirs = removeDirs ? [for (final f in files) f.parent] : const [];

  /// Makes [files] the files of a log made by [LoadLog.reader]: threads
  /// report their file one after another.
  void setFiles(List<File> files, {bool removeDirs = false}) {
    if (_raf != null || files.isEmpty) return;
    _files = files;
    _ownedDirs = removeDirs ? [for (final f in files) f.parent] : const [];
  }

  /// Every file of this log (one, unless several threads wrote it).
  List<File> get files => _files ?? [file];
  List<File>? _files;
  List<Directory> _ownedDirs = const [];

  bool wantsBody(bool pass) => switch (capture) {
    BodyCapture.none => false,
    BodyCapture.failures => !pass,
    BodyCapture.all => true,
  };

  /// Decodes at most [bodyLimitBytes] of [bytes] if the budget allows.
  ({String? body, bool truncated}) takeBody(List<int> bytes) {
    if (_bodyBytes >= bodyBudgetBytes) {
      bodiesDropped++;
      return (body: null, truncated: false);
    }
    final truncated = bytes.length > bodyLimitBytes;
    final slice = truncated ? bytes.sublist(0, bodyLimitBytes) : bytes;
    _bodyBytes += slice.length;
    return (
      body: utf8.decode(slice, allowMalformed: true),
      truncated: truncated,
    );
  }

  void add(LoadLogEntry e) {
    if (_closed) return;
    count++;
    _pending
      ..add(utf8.encode(jsonEncode(e.toJson())))
      ..addByte(10);
    if (_pending.length >= blockBytes) _pump();
    recent.add(e);
    if (recent.length > recentLimit) recent.removeAt(0);
  }

  /// Writes what is waiting, block after block, until nothing is left.
  /// One write runs at a time; lines added meanwhile join the next block.
  Future<void> _pump() => _writing ??= () async {
    try {
      while (_pending.isNotEmpty && _writeError == null) {
        final Uint8List block = _pending.takeBytes();
        _pending = BytesBuilder(copy: false);
        _inFlight = block.length;
        try {
          await _raf!.writeFrom(block);
        } catch (e) {
          // A full disk or a removed folder: stop writing, keep counting.
          _writeError = e;
        } finally {
          _inFlight = 0;
        }
      }
    } finally {
      _writing = null;
    }
  }();

  /// For tests: closes the file under the log, as a removed disk would.
  Future<void> debugBreak() => _raf!.close();

  /// What went wrong writing the file, if anything did.
  Object? get writeError => _writeError;

  Future<void>? _closing;

  /// Flushes and closes the file; safe to call more than once.
  Future<void> close() {
    _closed = true;
    return _closing ??= () async {
      // A write may be running; let it finish, then write the rest.
      await _writing;
      await _pump();
      try {
        await _raf?.close();
      } catch (_) {}
    }();
  }

  /// Every entry, oldest first. Waits for the file to be closed first.
  Stream<LoadLogEntry> entries() async* {
    await close();
    final all = files;
    if (all.length == 1) {
      yield* _read(all.single);
      return;
    }
    // Each file is in the order its calls finished: take the earliest
    // next entry among them, one at a time, so nothing is held but one
    // entry per file.
    final readers = [for (final f in all) StreamIterator(_read(f))];
    try {
      final heads = <LoadLogEntry?>[
        for (final r in readers) await r.moveNext() ? r.current : null,
      ];
      while (true) {
        var pick = -1;
        for (var i = 0; i < heads.length; i++) {
          final h = heads[i];
          if (h == null) continue;
          if (pick < 0 || h.offsetMs < heads[pick]!.offsetMs) pick = i;
        }
        if (pick < 0) break;
        yield heads[pick]!;
        heads[pick] = await readers[pick].moveNext()
            ? readers[pick].current
            : null;
      }
    } finally {
      for (final r in readers) {
        await r.cancel();
      }
    }
  }

  Stream<LoadLogEntry> _read(File f) => f
      .openRead()
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .where((l) => l.isNotEmpty)
      .map((l) => LoadLogEntry.fromJson(jsonDecode(l) as Map<String, dynamic>));

  Future<void> delete() async {
    await close();
    for (final f in files) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    for (final d in [?_ownedDir, ..._ownedDirs]) {
      try {
        await d.delete();
      } catch (_) {}
    }
  }
}
