import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/storage.dart';

import 'support/fake_keychain.dart';

void main() {
  late Directory tmp;
  File dataFile(String name) => File('${tmp.path}/apiworkbench/$name');

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('restflow_test');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test(
    'collections, environments and history round trip through disk',
    () async {
      final s = Storage(overrideDir: tmp);

      final col = CollectionModel(
        name: 'API',
        requests: [
          RequestModel(name: 'Get users', method: 'GET', url: 'https://x/u'),
        ],
      );
      await s.saveCollections([col]);

      final env = EnvironmentModel(
        name: 'Dev',
        variables: [KV(key: 'base', value: 'https://x')],
      );
      await s.saveEnvironments([env], env.id);

      await s.saveHistory([
        HistoryEntry(
          request: RequestModel(url: 'https://x'),
          statusCode: 200,
          durationMs: 42,
          at: DateTime.now(),
        ),
      ]);

      // Fresh instance = fresh read from disk.
      final s2 = Storage(overrideDir: tmp);
      final cols = await s2.loadCollections();
      expect(cols.single.name, 'API');
      expect(cols.single.requests.single.name, 'Get users');

      final (envs, activeId) = await s2.loadEnvironments();
      expect(envs.single.variables.single.key, 'base');
      expect(activeId, env.id);

      final hist = await s2.loadHistory();
      expect(hist.single.statusCode, 200);
    },
  );

  test('corrupt file is treated as empty, not a crash', () async {
    await File(
      '${tmp.path}/apiworkbench/collections.json',
    ).create(recursive: true).then((f) => f.writeAsString('{not json'));
    final s = Storage(overrideDir: tmp);
    expect(await s.loadCollections(), isEmpty);
  });

  group('damaged files', () {
    setUp(() => Directory('${tmp.path}/apiworkbench').createSync());

    test('a file that is not JSON is set aside, never overwritten', () async {
      dataFile('collections.json').writeAsStringSync('[{"name": "API", ');
      final s = Storage(overrideDir: tmp);
      expect(await s.loadCollections(), isEmpty);

      final aside = s.setAsideFiles.single;
      expect(aside, startsWith('collections.json.damaged-'));
      expect(dataFile('collections.json').existsSync(), isFalse);

      // The next save writes a new file next to the damaged one.
      await s.saveCollections([CollectionModel(name: 'New')]);
      expect(dataFile(aside).readAsStringSync(), '[{"name": "API", ');
      expect(dataFile('collections.json').readAsStringSync(), contains('New'));
    });

    test('a file of the wrong shape or type is set aside too', () async {
      const files = {
        'collections.json': '[42]',
        'environments.json': '{"environments": "none"}',
        'globals.json': '{"k": "v"}',
        'settings.json': '{"connectTimeoutS": "soon"}',
        'history.json': '[{"request": "GET /"}]',
      };
      for (final e in files.entries) {
        dataFile(e.key).writeAsStringSync(e.value);
      }
      final s = Storage(overrideDir: tmp);
      expect(await s.loadCollections(), isEmpty);
      final (envs, active) = await s.loadEnvironments();
      expect(envs, isEmpty);
      expect(active, isNull);
      envs.add(EnvironmentModel(name: 'still growable'));
      expect(await s.loadGlobals(), isEmpty);
      expect((await s.loadSettings()).connectTimeoutS, 30);
      expect(await s.loadHistory(), isEmpty);

      expect(s.setAsideFiles, hasLength(files.length));
      for (final e in files.entries) {
        final aside = s.setAsideFiles.singleWhere(
          (n) => n.startsWith('${e.key}.damaged-'),
        );
        expect(dataFile(aside).readAsStringSync(), e.value);
        expect(dataFile(e.key).existsSync(), isFalse);
      }
    });

    test('a sound file is left where it is', () async {
      final s = Storage(overrideDir: tmp);
      await s.saveCollections([CollectionModel(name: 'API')]);
      final again = Storage(overrideDir: tmp);
      expect((await again.loadCollections()).single.name, 'API');
      expect(again.setAsideFiles, isEmpty);
    });
  });

  group('failed writes', () {
    test('are reported, and cleared by the next write that lands', () async {
      final s = Storage(overrideDir: tmp);
      final changes = <String?>[];
      s.saveError.addListener(() => changes.add(s.saveError.value));
      await s.saveCollections([CollectionModel(name: 'One')]);
      expect(s.saveError.value, isNull);

      // A folder where the temporary file goes: the write cannot start.
      final block = Directory('${dataFile('collections.json').path}.tmp')
        ..createSync();
      await expectLater(
        s.saveCollections([CollectionModel(name: 'Two')]),
        throwsA(isA<FileSystemException>()),
      );
      expect(s.saveError.value, startsWith('Could not save collections.json'));
      expect(dataFile('collections.json').readAsStringSync(), contains('One'));

      // Another document landing does not hide that this one is unsaved.
      await s.saveGlobals([KV(key: 'a', value: 'b')]);
      expect(s.saveError.value, startsWith('Could not save collections.json'));

      block.deleteSync();
      await s.saveCollections([CollectionModel(name: 'Three')]);
      expect(s.saveError.value, isNull);
      expect(changes, [startsWith('Could not save collections.json'), null]);
    });

    test('a save nobody waits for does not raise an unhandled error', () async {
      final s = Storage(overrideDir: tmp);
      await s.open();
      Directory('${dataFile('globals.json').path}.tmp').createSync();
      s.saveGlobals([KV(key: 'a', value: 'b')]); // not awaited
      await s.flush();
      expect(s.saveError.value, startsWith('Could not save globals.json'));
    });
  });

  group('queued writes', () {
    test('only the newest waiting content is written', () async {
      final keychain = FakeKeychain();
      final s = Storage(overrideDir: tmp, keychain: keychain);
      await s.open();
      CollectionModel col(int n) => CollectionModel(
        id: 'c1',
        name: 'Save $n',
        requests: [
          RequestModel(
            id: 'r1',
            authType: AuthType.bearer,
            bearerToken: 'token-$n',
          ),
        ],
      );
      // Twenty saves in a row, as an editor makes while someone types.
      final saves = [
        for (var n = 1; n <= 20; n++) s.saveCollections([col(n)]),
      ];
      await Future.wait(saves);

      // The first started at once; the rest became one write of the last.
      expect(keychain.writes, 2);
      expect(keychain.items.values.single, contains('token-20'));
      final saved = jsonDecode(dataFile('collections.json').readAsStringSync());
      expect((saved as List).single['name'], 'Save 20');
    });

    test('writes to different files do not wait for each other', () async {
      final s = Storage(overrideDir: tmp);
      await Future.wait([
        for (var n = 0; n < 5; n++) s.writeJson('doc-$n.json', {'n': n}),
      ]);
      for (var n = 0; n < 5; n++) {
        expect(await s.readJson('doc-$n.json'), {'n': n});
      }
    });

    test('a removed document stays removed', () async {
      final s = Storage(overrideDir: tmp);
      await s.writeJson('doc.json', {'n': 1});
      final write = s.writeJson('doc.json', {'n': 2});
      final delete = s.deleteJson('doc.json');
      await Future.wait([write, delete]);
      await s.flush();
      expect(dataFile('doc.json').existsSync(), isFalse);
      expect(await s.readJson('doc.json'), isNull);
    });
  });

  group('request history', () {
    HistoryEntry entry(String url) => HistoryEntry(
      request: RequestModel(url: url),
      statusCode: 200,
      durationMs: 1,
      at: DateTime(2026, 12),
    );

    test('every save writes all entries, newest first', () async {
      final s = Storage(overrideDir: tmp);
      final history = [entry('https://x.test/1')];
      await s.saveHistory(history);
      history.insert(0, entry('https://x.test/2'));
      await s.saveHistory(history);
      history.insert(0, entry('https://x.test/3'));
      history.removeLast();
      await s.saveHistory(history);

      final back = await Storage(overrideDir: tmp).loadHistory();
      expect(back.map((e) => e.request.url), [
        'https://x.test/3',
        'https://x.test/2',
      ]);
      expect(back.map((e) => e.id), history.map((e) => e.id));
    });

    test('a value that becomes a secret is blanked in older entries', () async {
      final s = Storage(overrideDir: tmp);
      final history = [entry('https://x.test/a?key=hunter2-hunter2')];
      await s.saveHistory(history);
      expect(
        dataFile('history.json').readAsStringSync(),
        contains('hunter2-hunter2'),
      );

      await s.saveGlobals([
        KV(key: 'key', value: 'hunter2-hunter2', secret: true),
      ]);
      history.insert(0, entry('https://x.test/b'));
      await s.saveHistory(history);
      expect(
        dataFile('history.json').readAsStringSync(),
        isNot(contains('hunter2-hunter2')),
      );
    });

    test('a long body is kept shortened, with a note', () {
      expect(historyBody('short'), 'short');
      final exact = 'a' * historyBodyLimit;
      expect(historyBody(exact), exact);

      final kept = historyBody('${'a' * historyBodyLimit}tail');
      expect(kept, '$exact$historyBodyNote');
      // Shortening what was shortened changes nothing.
      expect(historyBody(kept), kept);

      // A character of two code units is not cut in half.
      final emoji = historyBody('${'a' * (historyBodyLimit - 1)}\u{1F600}!');
      expect(emoji, '${'a' * (historyBodyLimit - 1)}$historyBodyNote');
    });
  });

  test(
    'version history files are migrated once, then left alone at start',
    () async {
      Directory('${tmp.path}/apiworkbench').createSync();
      // A history file from before snapshots left out secrets.
      final old = jsonEncode({
        'snapshots': [
          {
            't': 1,
            'h': 'old',
            's': 'Initial snapshot',
            'c': jsonEncode(
              CollectionModel(
                id: 'c1',
                name: 'API',
                requests: [
                  RequestModel(
                    id: 'r1',
                    authType: AuthType.bearer,
                    bearerToken: 'hunter2-token',
                  ),
                ],
              ).toJson(),
            ),
          },
        ],
      });
      dataFile('history-c1.json').writeAsStringSync(old);

      final first = Storage(overrideDir: tmp);
      await first.open();
      await first.flush();
      final migrated = dataFile('history-c1.json').readAsStringSync();
      expect(migrated, isNot(contains('hunter2-token')));
      expect(jsonDecode(migrated)['v'], 2);
      expect(dataFile(Storage.migrationsFile).existsSync(), isTrue);

      // Later starts do not open history files at all: one that could not
      // even be parsed is still where it was.
      dataFile('history-c2.json').writeAsStringSync('{nope');
      final later = Storage(overrideDir: tmp);
      await later.open();
      await later.flush();
      expect(later.setAsideFiles, isEmpty);
      expect(dataFile('history-c2.json').readAsStringSync(), '{nope');
    },
  );
}
