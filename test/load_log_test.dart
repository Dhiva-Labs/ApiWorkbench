import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/services/load_log.dart';
import 'package:flutter_test/flutter_test.dart';

LoadLogEntry _entry(int i) => LoadLogEntry(
  seq: i,
  offsetMs: i,
  startedAt: DateTime.utc(2026),
  vu: i % 100,
  iteration: i ~/ 100,
  step: 1,
  name: 'List items',
  method: 'GET',
  url: 'http://127.0.0.1:1/items?page=$i',
  status: 200,
  durationMs: 21,
  sizeBytes: 300,
  pass: true,
);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('aw-load-log'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a long run is written in blocks and never queues more than the '
      'backlog limit', () async {
    final log = await LoadLog.create(dir, BodyCapture.none);
    const total = 200000;
    var most = 0;
    var waits = 0;
    for (var i = 1; i <= total; i++) {
      log.add(_entry(i));
      if (log.unwrittenBytes > most) most = log.unwrittenBytes;
      final wait = log.drained;
      if (wait != null) {
        waits++;
        await wait;
      }
    }
    await log.close();

    // One entry is under 400 bytes: the queue can pass the limit by one.
    expect(most, lessThan(LoadLog.backlogBytes + 400));
    expect(waits, greaterThan(0), reason: 'the writer was asked to wait');
    expect(log.count, total);
    expect(log.unwrittenBytes, 0);
    expect(log.writeError, isNull);

    var lines = 0;
    var last = 0;
    await for (final line
        in log.file
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      lines++;
      last = (jsonDecode(line) as Map)['seq'] as int;
    }
    expect(lines, total, reason: 'every call is in the file');
    expect(last, total, reason: 'in the order they were added');
  });

  test(
    'logs made at the same moment in one folder get files of their own',
    () async {
      // The threads of one run do this; on Windows the clock often gives
      // them the same time.
      final logs = await Future.wait([
        for (var i = 0; i < 8; i++) LoadLog.create(dir, BodyCapture.none),
      ]);
      expect(logs.map((l) => l.file.path).toSet(), hasLength(8));
      for (var i = 0; i < logs.length; i++) {
        logs[i].add(_entry(i + 1));
      }
      for (final l in logs) {
        await l.close();
        expect(await l.file.readAsLines(), hasLength(1));
      }
    },
  );

  test('a short run reaches the file on close', () async {
    final log = await LoadLog.create(dir, BodyCapture.none);
    for (var i = 1; i <= 3; i++) {
      log.add(_entry(i));
    }
    expect(log.drained, isNull, reason: 'nothing to wait for');
    final entries = await log.entries().toList();
    expect(entries.map((e) => e.seq), [1, 2, 3]);
    expect(log.recent.length, 3);
  });

  test(
    'entries added after close are ignored and close can be repeated',
    () async {
      final log = await LoadLog.create(dir, BodyCapture.none);
      log.add(_entry(1));
      await log.close();
      log.add(_entry(2));
      await log.close();
      expect(await log.file.readAsLines(), hasLength(1));
    },
  );

  test('a file that can no longer be written does not stop the run', () async {
    final broken = await LoadLog.create(dir, BodyCapture.none);
    // Closing the file under the log stands in for a full or removed disk.
    await broken.debugBreak();
    for (var i = 1; i <= 2000; i++) {
      broken.add(_entry(i));
      final wait = broken.drained;
      if (wait != null) await wait;
    }
    await broken.close();
    expect(broken.count, 2000);
    expect(broken.writeError, isNotNull);
  });
}
