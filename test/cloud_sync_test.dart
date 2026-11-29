import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/services/cloud/keychain_token_store.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_cloud/fake_cloud.dart';
import 'support/fake_keychain.dart';
import 'support/secret_fixtures.dart';
import 'support/temp_dir.dart';

/// Plays the person's browser: approves on the cloud's page and follows
/// the redirect back to the app's loopback listener.
Future<void> approve(FakeCloud cloud, Uri authorizeUrl, FakeUser user) async {
  final q = authorizeUrl.queryParameters;
  final code = cloud.auth.issueCode(
    user: user,
    clientId: q['client_id']!,
    redirectUri: q['redirect_uri']!,
    challenge: q['code_challenge']!,
    deviceName: q['device_name'],
  );
  final back = Uri.parse(
    q['redirect_uri']!,
  ).replace(queryParameters: {'code': code, 'state': q['state']!});
  final client = HttpClient();
  try {
    await (await client.getUrl(back)).close().then((r) => r.drain<void>());
  } finally {
    client.close(force: true);
  }
}

Future<void> until(
  bool Function() done, {
  required String what,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final end = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// One install of ApiWorkbench with its own data folder and keychain,
/// using the app's real cloud client: tokens in the keychain, sync state
/// in the data folder.
class Device {
  Device(this.name);

  final String name;
  final keychain = FakeKeychain();
  late Directory dir;
  late AppState state;

  String get data => '${dir.path}/apiworkbench';

  Future<void> open() async {
    dir = await Directory.systemTemp.createTemp('aw_cloud_$name');
    state = AppState(
      storage: Storage(overrideDir: dir, keychain: keychain),
    );
    while (!state.loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await state.cloud.init();
  }

  Future<void> signIn(FakeCloud cloud, FakeUser user) async {
    expect(await state.cloud.setServer('${cloud.baseUrl}'), isNull);
    state.cloud.openBrowser = (url) => unawaited(approve(cloud, url, user));
    await state.cloud.signIn();
    expect(state.cloud.isSignedIn, isTrue, reason: state.cloud.error);
  }

  Set<String> get names => {for (final c in state.collections) c.name};

  /// Every file in the data folder but the cloud's own two, by content.
  Future<Map<String, String>> files() async {
    await state.flushPending();
    return {
      for (final f in Directory(data).listSync().whereType<File>())
        if (!{
          'cloud.json',
          'cloud-sync.json',
        }.contains(f.uri.pathSegments.last))
          f.uri.pathSegments.last: f.readAsStringSync(),
    };
  }

  Future<void> close() async {
    await state.flushPending();
    state.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await deleteTempDir(dir);
  }
}

void main() {
  late FakeCloud cloud;
  late FakeUser user;

  setUp(() async {
    cloud = await FakeCloud.start();
    user = cloud.addUser('ada@example.com');
  });

  tearDown(() => cloud.close());

  FakeWorkspace server() => cloud.workspace(user.workspaceIds.first);

  bool touchedSync() => cloud.requests.any(
    (r) =>
        r.contains('/sync/') || r.contains('/docs/') || r.contains('/events'),
  );

  test('signing in syncs nothing; one collection turned on goes up alone, '
      'without secrets', () async {
    final a = Device('a');
    await a.open();
    addTearDown(a.close);
    a.state
      ..putCollection(secretCollection())
      ..addCollection('Not synced')
      ..putEnvironment(secretEnvironment())
      ..replaceGlobals(secretGlobals());

    await a.signIn(cloud, user);
    // The session is in the keychain, and in no file.
    final item = a.keychain.items[KeychainTokenStore.key];
    expect(item, isNotNull);
    final access = (jsonDecode(item!) as Map)['access_token'] as String;
    for (final text in (await a.files()).values) {
      expect(text, isNot(contains(access)));
    }
    // Signed in, workspace picked, nothing turned on: no sync at all.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(a.state.cloud.settings.workspaceId, isNotNull);
    expect(a.state.cloud.isSyncOn, isFalse);
    expect(touchedSync(), isFalse, reason: '${cloud.requests}');

    await a.state.cloud.setCollectionSync('col-1', true);
    await until(
      () => server().liveContent.containsKey('aw.collection/col-1'),
      what: 'the collection to upload',
    );
    await until(() => a.state.cloud.lastReport != null, what: 'a report');
    expect(server().liveContent.keys, ['aw.collection/col-1']);
    final uploaded = jsonEncode(server().liveContent);
    for (final s in fixtureSecrets) {
      expect(uploaded, isNot(contains(s)), reason: '$s was uploaded');
    }
    expect(uploaded, contains('https://api.example.com/orders'));
    // Uploading changed nothing here.
    expect(
      a.state.collectionById('col-1')!.auth.bearerToken,
      'col-bearer-0001',
    );
  });

  test(
    'two devices: items arrive, credentials stay on each device, both '
    'versions survive a conflict, and signing out leaves files alone',
    () async {
      final a = Device('a');
      await a.open();
      addTearDown(a.close);
      a.state
        ..putCollection(secretCollection())
        ..putEnvironment(secretEnvironment());
      await a.signIn(cloud, user);
      await a.state.cloud.setCollectionSync('col-1', true);
      await a.state.cloud.setEnvironmentSync('env-1', true);
      await until(
        () => server().liveContent.length == 2,
        what: 'both items to upload',
      );

      // A new device has nothing to turn on; it asks for items from others.
      final b = Device('b');
      await b.open();
      addTearDown(b.close);
      await b.signIn(cloud, user);
      expect(b.state.collections, isEmpty);
      await b.state.cloud.setReceive(true);
      await until(
        () =>
            b.state.collectionById('col-1') != null &&
            b.state.environments.length == 1,
        what: 'B to receive both items',
      );
      final onB = b.state.collectionById('col-1')!;
      expect(onB.auth.bearerToken, '');
      expect(b.state.environments.single.variables.last.value, '');

      // B fills in its own token: nothing is uploaded for that.
      final pushes = cloud.requests.where((r) => r.startsWith('PUT')).length;
      onB.auth.bearerToken = 'b-own-token';
      b.state.updateCollections();
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(cloud.requests.where((r) => r.startsWith('PUT')).length, pushes);

      // A renames it: B gets the new name and keeps its own token.
      a.state.renameCollection(a.state.collectionById('col-1')!, 'Orders v2');
      await until(
        () => b.state.collectionById('col-1')?.name == 'Orders v2',
        what: 'the rename to reach B',
      );
      expect(b.state.collectionById('col-1')!.auth.bearerToken, 'b-own-token');

      // B edits a request: A gets it and keeps its own credentials.
      b.state.collectionById('col-1')!.requests.first.url =
          'https://api.example.com/orders?v=2';
      b.state.updateCollections();
      await until(
        () =>
            a.state.collectionById('col-1')?.requests.first.url ==
            'https://api.example.com/orders?v=2',
        what: 'the edit to reach A',
      );
      final onA = a.state.collectionById('col-1')!;
      expect(onA.auth.bearerToken, 'col-bearer-0001');
      expect(
        onA.requests.first.auth.params['accessToken'],
        'oauth-access-0003',
      );
      final uploaded = jsonEncode(server().liveContent);
      expect(uploaded, isNot(contains('b-own-token')));
      expect(uploaded, isNot(contains('col-bearer-0001')));

      // Both rename it at once: both versions are kept, one as a copy.
      await a.state.cloud.setReceive(true);
      a.state.renameCollection(a.state.collectionById('col-1')!, 'From A');
      b.state.renameCollection(b.state.collectionById('col-1')!, 'From B');
      await until(
        () =>
            a.names.length == 2 &&
            setEquals(a.names, b.names) &&
            a.names.any((n) => n.endsWith('(conflict)')),
        what: 'both devices to keep both versions',
      );
      expect(
        a.names,
        anyOf({'From A', 'From B (conflict)'}, {'From B', 'From A (conflict)'}),
      );
      expect([
        ...a.state.cloud.conflicts,
        ...b.state.cloud.conflicts,
      ], isNotEmpty);

      // Deleting a synced item here deletes it on the other device.
      final copy = a.state.collections.firstWhere(
        (c) => c.name.endsWith('(conflict)'),
      );
      a.state.deleteCollection(copy);
      await until(
        () => b.state.collectionById(copy.id) == null,
        what: 'the deletion to reach B',
      );

      // Signing out: the files stay exactly as they were, the session and
      // the sync state go, and nothing more is sent.
      await until(() => !b.state.cloud.syncing, what: 'B to settle');
      final before = await b.files();
      await b.state.cloud.signOut();
      expect(await b.files(), before);
      expect(b.keychain.items.containsKey(KeychainTokenStore.key), isFalse);
      expect(File('${b.data}/cloud-sync.json').existsSync(), isFalse);
      expect(b.state.cloud.hasClient, isFalse);
      expect(b.state.cloud.settings.hasSelection, isFalse);
      // A goes quiet too, so any request from here on would be B's.
      await a.state.cloud.signOut();
      final sent = cloud.requests.length;
      b.state.renameCollection(b.state.collections.first, 'Offline edit');
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(cloud.requests.length, sent);
      expect(b.state.collections.first.name, 'Offline edit');
    },
  );
}
