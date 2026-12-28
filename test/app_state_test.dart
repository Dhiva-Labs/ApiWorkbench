import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'support/temp_dir.dart';

void main() {
  late Directory tmp;
  final storages = <Storage>[];
  final states = <AppState>[];

  Future<AppState> loadedState(Directory dir) async {
    final storage = Storage(overrideDir: dir);
    storages.add(storage);
    final state = AppState(storage: storage);
    states.add(state);
    while (!state.loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return state;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('restflow_state');
  });

  tearDown(() async {
    // Collection history and cookies write after a save; let them land so
    // the folder isn't deleted under a file being renamed.
    for (final s in states) {
      await s.flushPending();
    }
    states.clear();
    for (final s in storages) {
      await s.flush();
    }
    storages.clear();
    await deleteTempDir(tmp);
  });

  test(
    'fresh start: add environment works (regression: unmodifiable list)',
    () async {
      final state = await loadedState(tmp);
      final env = state.addEnvironment('Dev');
      env.variables.add(KV(key: 'base', value: 'https://x'));
      state.updateEnvironment();
      expect(state.environments.single.name, 'Dev');
      expect(state.activeEnvironmentId, env.id);
      expect(state.activeVars['base'], 'https://x');
    },
  );

  test('collections: save active tab, reopen focuses existing tab', () async {
    final state = await loadedState(tmp);
    state.activeTab!.request
      ..name = 'Get users'
      ..url = 'https://x/users';
    final col = state.addCollection('API');
    state.saveActiveTo(col);
    expect(col.requests.single.name, 'Get users');
    expect(state.activeTab!.dirty, isFalse);

    // Opening the saved request again must not create a duplicate tab.
    final tabCount = state.tabs.length;
    state.openRequest(col.requests.single, collectionId: col.id);
    expect(state.tabs.length, tabCount);
  });

  test('tabs: closing the last tab leaves one fresh tab', () async {
    final state = await loadedState(tmp);
    expect(state.tabs.length, 1);
    state.closeTab(0);
    expect(state.tabs.length, 1);
    expect(state.activeTab!.request.url, isEmpty);
  });

  test('state persists across instances', () async {
    final s1 = await loadedState(tmp);
    s1.addCollection('Persisted');
    final env = s1.addEnvironment('Prod');
    s1.setActiveEnvironment(env.id);
    await storages.first.flush();

    final s2 = await loadedState(tmp);
    expect(s2.collections.single.name, 'Persisted');
    expect(s2.activeEnvironment?.name, 'Prod');
  });

  test('import into an existing collection keeps folders and values', () async {
    final state = await loadedState(tmp);
    final target = state.addCollection('Shop')
      ..requests.add(RequestModel(name: 'Existing', folder: 'Orders'))
      ..variables.add(KV(key: 'baseUrl', value: 'https://mine.test'));
    final imported = CollectionModel(
      name: 'Billing API',
      requests: [
        RequestModel(name: 'Invoice', folder: 'Invoices'),
        RequestModel(name: 'Ping'),
      ],
      variables: [
        KV(key: 'baseUrl', value: 'https://theirs.test'),
        KV(key: 'apiKey', value: 'k'),
      ],
    );

    final added = state.addToCollection(target, [imported], folder: 'Orders');
    expect(added, (requests: 2, variables: 1));
    expect(target.requests.map((r) => '${r.folder}|${r.name}'), [
      'Orders|Existing',
      'Orders/Invoices|Invoice',
      'Orders|Ping',
    ]);
    expect(target.variableMap, {
      'baseUrl': 'https://mine.test', // existing value kept
      'apiKey': 'k',
    });

    final grouped = CollectionModel(
      name: 'A/B',
      requests: [RequestModel(name: 'G')],
    );
    state.addToCollection(target, [grouped], groupByCollection: true);
    expect(target.requests.last.folder, 'A∕B');

    await storages.first.flush();
    final reloaded = await loadedState(tmp);
    expect(reloaded.collections.single.requests.length, 4);
    expect(reloaded.collections.single.variables.length, 2);
  });

  test('history keeps a shortened copy of a long body', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.drain<void>();
      req.response.write('ok');
      await req.response.close();
    });
    final state = await loadedState(tmp);
    final body = 'x' * (historyBodyLimit + 1000);
    state.activeTab!.request
      ..method = 'POST'
      ..url = 'http://127.0.0.1:${server.port}/big'
      ..bodyType = BodyType.text
      ..body = body;
    await state.sendActive();
    expect(state.activeTab!.response!.statusCode, 200);
    expect(state.activeTab!.request.body, body, reason: 'the tab keeps it all');

    final kept = state.history.single.request.body;
    expect(kept.length, historyBodyLimit + historyBodyNote.length);
    expect(kept, endsWith(historyBodyNote));

    await state.flushPending();
    final reloaded = await loadedState(tmp);
    expect(reloaded.history.single.request.body, kept);
  });

  test('deleting a collection deletes its version history', () async {
    final state = await loadedState(tmp);
    final keep = state.addCollection('Keep');
    final gone = state.addCollection('Gone');
    await state.flushPending();
    File file(CollectionModel c) =>
        File('${tmp.path}/apiworkbench/history-${c.id}.json');
    expect(file(keep).existsSync(), isTrue);
    expect(file(gone).existsSync(), isTrue);

    state.deleteCollection(gone);
    await state.flushPending();
    expect(file(keep).existsSync(), isTrue);
    expect(file(gone).existsSync(), isFalse);
  });

  test(
    'saving keeps the request in its place and moves it between collections',
    () async {
      final state = await loadedState(tmp);
      final c = state.addCollection('C');
      for (final n in ['A', 'B', 'C']) {
        c.requests.add(RequestModel(name: n));
      }
      state.openRequest(c.requests[1], collectionId: c.id);
      state.activeTab!.request.url = 'https://changed.test';
      state.saveActiveTo(c);
      expect(c.requests.map((r) => r.name), ['A', 'B', 'C']);
      expect(c.requests[1].url, 'https://changed.test');

      final other = state.addCollection('Other');
      state.saveActiveTo(other);
      expect(c.requests.map((r) => r.name), ['A', 'C']);
      expect(other.requests.single.name, 'B');
      await state.flushPending();
    },
  );

  test('tabs: closing a tab keeps the active one active', () async {
    final state = await loadedState(tmp);
    state.activeTab!.request.name = 'A';
    for (final n in ['B', 'C', 'D']) {
      state.newTab(RequestModel(name: n));
    }
    String active() => state.activeTab!.request.name;

    state.selectTab(2);
    state.closeTab(0); // a tab to the left of the active one
    expect(active(), 'C');
    expect(state.activeTabIndex, 1);

    state.closeTab(2); // a tab to the right
    expect(active(), 'C');

    state.closeTab(1); // the active tab, which was the last one
    expect(active(), 'B');
    expect(state.tabs.map((t) => t.request.name), ['B']);
  });

  test('replacing a collection refreshes tabs without unsaved edits', () async {
    final state = await loadedState(tmp);
    final c = state.addCollection('Shop');
    c.requests.addAll([
      RequestModel(id: 'kept', name: 'Kept', url: 'https://old.test/kept'),
      RequestModel(id: 'gone', name: 'Gone', url: 'https://old.test/gone'),
      RequestModel(id: 'edit', name: 'Edited', url: 'https://old.test/edit'),
    ]);
    for (final r in c.requests) {
      state.openRequest(r, collectionId: c.id);
    }
    final unrelated = state.tabs.first; // the tab the app started with
    final kept = state.tabs.firstWhere((t) => t.request.id == 'kept');
    final edited = state.tabs.firstWhere((t) => t.request.id == 'edit');
    edited.request.url = 'https://typed.test';
    state.touchActive(); // the Edited tab is the active one

    // The same collection comes back with other content: a restored
    // version, or an import of the same workspace.
    final replacement = CollectionModel(
      id: c.id,
      name: 'Shop',
      requests: [
        RequestModel(id: 'kept', name: 'Kept', url: 'https://new.test/kept'),
        RequestModel(id: 'edit', name: 'Edited', url: 'https://new.test/edit'),
      ],
    );
    state.mergeWorkspace([replacement], const []);

    expect(state.tabs, [unrelated, kept, edited]); // Gone was closed
    expect(state.activeTab, edited);
    expect(kept.request.url, 'https://new.test/kept');
    // Saving the refreshed tab keeps what was restored.
    state.selectTab(state.tabs.indexOf(kept));
    state.saveActiveTo(replacement);
    expect(replacement.requests.first.url, 'https://new.test/kept');
    // Unsaved edits stay in their tab, and saving them is still possible.
    expect(edited.dirty, isTrue);
    expect(edited.request.url, 'https://typed.test');
    state.selectTab(state.tabs.indexOf(edited));
    state.saveActiveTo(replacement);
    expect(replacement.requests.last.url, 'https://typed.test');
  });

  test('a load that fails is reported, then tried again', () async {
    // Damaged files are set aside by Storage and never get here; this is
    // for whatever else stops the load (a folder that cannot be read).
    final storage = _FailingStorage(overrideDir: tmp);
    storages.add(storage);
    final state = AppState(storage: storage);
    states.add(state);
    for (var i = 0; i < 500 && state.loadError == null && !state.loaded; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(state.loaded, isFalse);
    expect(state.loadError, contains('Permission denied'));
    expect(state.dataFolder, '${tmp.path}/apiworkbench');

    storage.fail = false;
    await state.retryLoad();
    expect(state.loadError, isNull);
    expect(state.loaded, isTrue);
    expect(state.tabs, hasLength(1));
  });
}

/// A data folder that cannot be read until [fail] is cleared.
class _FailingStorage extends Storage {
  _FailingStorage({super.overrideDir});

  bool fail = true;

  @override
  Future<List<CollectionModel>> loadCollections() async {
    if (fail) throw const FileSystemException('Permission denied');
    return super.loadCollections();
  }
}
