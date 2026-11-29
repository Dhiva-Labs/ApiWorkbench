import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/cloud/cloud_content.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/state/cloud_doc_store.dart';
import 'package:dhiva_cloud/dhiva_cloud.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_keychain.dart';
import 'support/secret_fixtures.dart';
import 'support/temp_dir.dart';

void main() {
  late Directory tmp;
  late FakeKeychain keychain;
  late Storage storage;
  late AppState state;
  late CloudDocStore store;

  Future<AppState> load(Storage s) async {
    final st = AppState(storage: s);
    while (!st.loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await st.cloud.init();
    return st;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('aw_cloud_store');
    keychain = FakeKeychain();
    storage = Storage(overrideDir: tmp, keychain: keychain);
    state = await load(storage);
    store = CloudDocStore(
      app: state,
      settings: state.cloud.settings,
      saveSettings: () => state.cloud.settings.save(storage),
    );
  });

  tearDown(() async {
    await state.flushPending();
    state.dispose();
    await deleteTempDir(tmp);
  });

  /// The secret collection, environment and globals, saved the normal way.
  void plant() {
    state.putCollection(secretCollection());
    state.putEnvironment(secretEnvironment());
    state.replaceGlobals(secretGlobals());
  }

  DocKey colKey(String id) => DocKey(DocKinds.awCollection, id);
  DocKey envKey(String id) => DocKey(DocKinds.awEnvironment, id);

  test('nothing is listed until the person turns it on', () async {
    plant();
    state.addCollection('Another');
    expect(await store.list(), isEmpty);

    state.cloud.settings.collections.add('col-1');
    expect((await store.list()).map((d) => '${d.key}'), [
      'aw.collection/col-1',
    ]);

    state.cloud.settings.environments.add('env-1');
    expect((await store.list()).map((d) => '${d.key}'), [
      'aw.collection/col-1',
      'aw.environment/env-1',
    ]);

    state.cloud.settings.globals = true;
    expect((await store.list()).map((d) => '${d.key}'), [
      'aw.collection/col-1',
      'aw.environment/env-1',
      'aw.globals/globals',
    ]);
  });

  test('a password, a bearer token, a cookie and a secret variable value '
      'never appear in any document', () async {
    final c = CollectionModel(
      id: 'shop',
      name: 'Shop',
      auth: AuthConfig(type: AuthType.bearer, bearerToken: 'planted-bearer-1'),
      variables: [
        KV(key: 'apiKey', value: 'planted-secret-var-2', secret: true),
      ],
      requests: [
        RequestModel(
          id: 'login',
          name: 'Log in',
          url: 'https://shop.example.com/login',
          authType: AuthType.basic,
          basicUser: 'ada',
          basicPassword: 'planted-password-3',
          headers: [KV(key: 'Cookie', value: 'sid=planted-cookie-4')],
        ),
      ],
    );
    state.putCollection(c);
    plant();
    // A cookie in the jar and a request in History, which never sync.
    state.cookies.saveFromResponse(Uri.parse('https://shop.example.com/'), [
      'sid=planted-jar-cookie-5; Path=/',
    ]);
    state.history.add(
      HistoryEntry(
        request: RequestModel(bearerToken: 'planted-history-6'),
        statusCode: 200,
        durationMs: 1,
        at: DateTime(2026, 11, 29),
      ),
    );
    state.cloud.settings
      ..collections.addAll({'shop', 'col-1'})
      ..environments.add('env-1')
      ..globals = true;

    final docs = await store.list();
    expect(docs, hasLength(4));
    final text = jsonEncode([for (final d in docs) d.content]);
    for (final s in [
      'planted-bearer-1',
      'planted-secret-var-2',
      'planted-password-3',
      'planted-cookie-4',
      'planted-jar-cookie-5',
      'planted-history-6',
      ...fixtureSecrets,
    ]) {
      expect(text, isNot(contains(s)), reason: '$s was in a document');
    }
    expect(text, contains('https://shop.example.com/login'));
    expect(text, contains('ada'));
  });

  test('an incoming update keeps the local credentials, through the '
      'normal save path', () async {
    plant();
    state.cloud.settings.collections.add('col-1');
    final mine = (await store.read(colKey('col-1')))!;
    final content = Map<String, Object?>.of(mine.content);
    content['name'] = 'Orders (renamed elsewhere)';

    final written = await store.write(
      LocalDoc(kind: DocKinds.awCollection, id: 'col-1', content: content),
    );
    final c = state.collectionById('col-1')!;
    expect(c.name, 'Orders (renamed elsewhere)');
    expect(c.auth.bearerToken, 'col-bearer-0001');
    expect(c.requests.first.auth.params['accessToken'], 'oauth-access-0003');
    expect(state.collections, hasLength(1));
    // What it returns is what list() reports from now on.
    expect(
      contentHash(written.content),
      contentHash((await store.read(colKey('col-1')))!.content),
    );

    // Saved like any edit: the file has no credentials, the keychain has
    // them, and they come back on the next start.
    await state.flushPending();
    final file = await File(
      '${tmp.path}/apiworkbench/collections.json',
    ).readAsString();
    expect(file, contains('Orders (renamed elsewhere)'));
    expect(file, isNot(contains('col-bearer-0001')));
    final again = await load(Storage(overrideDir: tmp, keychain: keychain));
    expect(again.collectionById('col-1')!.auth.bearerToken, 'col-bearer-0001');
    again.dispose();
  });

  test('a new item from the cloud is added and turned on', () async {
    final doc = LocalDoc(
      kind: DocKinds.awCollection,
      id: 'new-1',
      title: 'From elsewhere',
      content: collectionForCloud(
        CollectionModel(id: 'new-1', name: 'From elsewhere'),
      ),
    );
    await store.write(doc);
    expect(state.collectionById('new-1')?.name, 'From elsewhere');
    expect(state.cloud.settings.collections, contains('new-1'));
    expect((await store.list()).single.id, 'new-1');
  });

  test(
    'content this app cannot read is rejected, and changes nothing',
    () async {
      plant();
      state.cloud.settings.collections.add('col-1');
      await expectLater(
        store.write(
          const LocalDoc(
            kind: DocKinds.awCollection,
            id: 'col-1',
            title: 'Orders',
            content: {'requests': 'not a list'},
          ),
        ),
        throwsA(isA<DocumentRejectedException>()),
      );
      expect(state.collectionById('col-1')!.name, 'Orders');
      expect(
        state.collectionById('col-1')!.auth.bearerToken,
        'col-bearer-0001',
      );
    },
  );

  test('a deletion from the cloud removes only an item that syncs', () async {
    plant();
    await store.remove(colKey('col-1'));
    await store.remove(envKey('env-1'));
    await store.remove(const DocKey(DocKinds.awGlobals, 'globals'));
    expect(state.collectionById('col-1'), isNotNull);
    expect(state.environments, hasLength(1));
    expect(state.globals, hasLength(1));

    state.cloud.settings
      ..collections.add('col-1')
      ..environments.add('env-1')
      ..globals = true;
    await store.remove(colKey('col-1'));
    await store.remove(envKey('env-1'));
    await store.remove(const DocKey(DocKinds.awGlobals, 'globals'));
    expect(state.collectionById('col-1'), isNull);
    expect(state.environments, isEmpty);
    // The globals are never cleared: their sync is turned off instead.
    expect(state.globals.single.value, 'global-secret-0013');
    expect(state.cloud.settings.globals, isFalse);
    // Removed by the cloud, so not reported as a deletion made here.
    expect(state.cloud.settings.deleted, isEmpty);
  });

  test(
    'only an item the person deleted here is deleted in the cloud',
    () async {
      plant();
      state.cloud.settings.collections.add('col-1');
      // Missing without having been deleted (a file that could not be read):
      // it counts as present, so the cloud copy is left alone.
      final c = state.collectionById('col-1')!;
      state.collections.remove(c);
      expect(await store.exists(colKey('col-1')), isTrue);
      expect(await store.list(), isEmpty);

      // Deleted by the person: it goes.
      state.collections.add(c);
      state.deleteCollection(c);
      expect(state.cloud.settings.deleted, {'aw.collection/col-1'});
      expect(state.cloud.settings.collections, isEmpty);
      expect(await store.exists(colKey('col-1')), isFalse);

      // Turned off: what happens in the cloud stays out.
      state.cloud.settings
        ..stopped.add('aw.collection/gone')
        ..receive = true;
      expect(await store.exists(colKey('gone')), isTrue);
      expect(await store.exists(colKey('never-here')), isFalse);
    },
  );

  test('items from other devices come in only when asked for', () async {
    // Passed over as if present here, so the engine does not bring it in.
    expect(await store.exists(colKey('from-elsewhere')), isTrue);
    expect(await store.exists(envKey('from-elsewhere')), isTrue);
    state.cloud.settings.receive = true;
    expect(await store.exists(colKey('from-elsewhere')), isFalse);
    expect(await store.exists(envKey('from-elsewhere')), isFalse);
    // The globals never come in unless their own switch is on.
    expect(
      await store.exists(const DocKey(DocKinds.awGlobals, 'globals')),
      isTrue,
    );
  });

  test(
    'a conflict copy is named "(conflict)" and keeps the credentials',
    () async {
      plant();
      state.cloud.settings.collections.add('col-1');
      final mine = (await store.read(colKey('col-1')))!;
      final copy = store.duplicate(mine, 'copy-1');
      expect(copy.title, 'Orders (conflict)');
      await store.write(copy);

      final written = state.collectionById('copy-1')!;
      expect(written.name, 'Orders (conflict)');
      expect(written.auth.bearerToken, 'col-bearer-0001');
      expect(
        written.requests.map((r) => r.id),
        isNot(contains('req-1')),
        reason: 'saving into one would remove it from the other',
      );
      expect(
        written.requests.first.auth.params['refreshToken'],
        'oauth-refresh-0004',
      );
      expect(state.cloud.settings.collections, {'col-1', 'copy-1'});
    },
  );

  test('a globals conflict merges both sets and uploads the merge', () async {
    state.replaceGlobals([
      KV(key: 'a', value: 'mine'),
      KV(key: 'token', value: 'global-secret-0013', secret: true),
    ]);
    state.cloud.settings.globals = true;
    final local = (await store.read(
      const DocKey(DocKinds.awGlobals, 'globals'),
    ))!;
    final resolution = await store.resolve(
      SyncConflict(
        reason: ConflictReason.alreadyExists,
        local: local,
        server: RemoteDoc(
          kind: DocKinds.awGlobals,
          id: 'globals',
          rev: 3,
          contentHash: 'x',
          deleted: false,
          content: {
            'variables': [
              {'k': 'a', 'v': 'theirs'},
              {'k': 'b', 'v': 'theirs'},
            ],
          },
        ),
        lastSynced: null,
      ),
    );
    expect(resolution, ConflictResolution.keepLocal);
    expect(
      {for (final v in state.globals) v.key: v.value},
      {'a': 'mine', 'token': 'global-secret-0013', 'b': 'theirs'},
    );
    // The upload is the merged set, still without the secret.
    expect(jsonEncode(local.content), contains('"b"'));
    expect(jsonEncode(local.content), isNot(contains('global-secret-0013')));
  });
}
