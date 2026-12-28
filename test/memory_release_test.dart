import 'dart:io';

import 'package:api_workbench/services/memory_release.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    MemoryRelease.enabled = true;
    MemoryRelease.delay = const Duration(milliseconds: 60);
    MemoryRelease.released = 0;
  });
  tearDown(() => MemoryRelease.enabled = false);

  test('is off by default under flutter test', () {
    expect(Platform.environment.containsKey('FLUTTER_TEST'), isTrue);
  });

  test('gives memory back on Linux and does nothing elsewhere', () async {
    // Something for the C library to have kept: the bytes of a file read.
    final f = File('${Directory.systemTemp.path}/aw-release-$pid.bin')
      ..writeAsBytesSync(List.filled(8 * 1024 * 1024, 7));
    addTearDown(f.deleteSync);
    f.readAsBytesSync();
    final gave = await MemoryRelease.now();
    if (Platform.isLinux) {
      expect(MemoryRelease.supported, isTrue);
      expect(MemoryRelease.released, 1);
    } else {
      expect(MemoryRelease.supported, isFalse);
      expect(gave, isFalse);
      expect(MemoryRelease.released, 0);
    }
  });

  test('many closings in a row cost one release', () async {
    for (var i = 0; i < 5; i++) {
      MemoryRelease.soon();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(MemoryRelease.released, 0, reason: 'still waiting');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(MemoryRelease.released, MemoryRelease.supported ? 1 : 0);
  });

  test('nothing is scheduled when switched off', () async {
    MemoryRelease.enabled = false;
    MemoryRelease.soon();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(MemoryRelease.released, 0);
  });
}
