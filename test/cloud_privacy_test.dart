import 'dart:io';

import 'package:api_workbench/main.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/cloud/cloud_settings.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/services/workspace.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:dhiva_cloud/dhiva_cloud.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';

import 'support/fake_keychain.dart';
import 'support/secret_fixtures.dart';
import 'support/temp_dir.dart';

/// The rule ApiWorkbench is sold on: no account, and nothing sent to Dhiva
/// Labs unless the person signs in. The app's start-up and main state
/// flows run signed out with every way to the cloud recording a touch and
/// failing: the cloud client's HTTP client, socket and WebSocket
/// connectors, building a cloud client at all, and any `dart:io` socket or
/// HTTP connection made in the zone. Touches are recorded as well as
/// thrown, because some paths catch errors.
void main() {
  late List<String> touches;

  /// Builds a cloud client whose every way out fails. Building one at all
  /// while signed out is already a touch.
  Future<DhivaCloud> failingCloud(Uri server) async {
    touches.add('cloud client built for $server');
    return DhivaCloud(
      DhivaCloudConfig(
        baseUrl: server,
        clientId: 'apiworkbench',
        deviceName: 'test',
        tokenStore: MemoryTokenStore(),
        syncStateStore: MemorySyncStateStore(),
        httpClient: MockClient((r) async {
          touches.add('HTTP ${r.method} ${r.url}');
          throw TestFailure('request while signed out: ${r.url}');
        }),
        socketConnector: (url, _, _) {
          touches.add('socket $url');
          throw TestFailure('socket while signed out: $url');
        },
        webSocketConnector: (url, _) {
          touches.add('websocket $url');
          throw TestFailure('websocket while signed out: $url');
        },
      ),
    );
  }

  /// Runs [body] with every `dart:io` connection recording a touch.
  Future<T> guarded<T>(Future<T> Function() body) =>
      HttpOverrides.runWithHttpOverrides(
        () => IOOverrides.runZoned(
          body,
          socketConnect:
              (host, port, {sourceAddress, sourcePort = 0, timeout}) {
                touches.add('dart:io connect $host:$port');
                throw TestFailure('Socket.connect while signed out');
              },
          socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) {
            touches.add('dart:io startConnect $host:$port');
            throw TestFailure('Socket.startConnect while signed out');
          },
        ),
        _RecordingHttp((t) => touches.add(t)),
      );

  late Directory tmp;
  late FakeKeychain keychain;

  setUp(() async {
    touches = [];
    tmp = await Directory.systemTemp.createTemp('aw_cloud_privacy');
    keychain = FakeKeychain();
  });

  tearDown(() => deleteTempDir(tmp));

  Future<AppState> start() async {
    final state = AppState(
      storage: Storage(overrideDir: tmp, keychain: keychain),
      cloudClients: failingCloud,
    );
    while (!state.loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await state.cloud.init();
    return state;
  }

  test('start-up and the main flows send nothing and build no cloud client '
      'while signed out', () async {
    await guarded(() async {
      // A fresh install, then everything people do every day.
      final state = await start();
      expect(state.cloud.isSignedIn, isFalse);

      final col = state.addCollection('Shop');
      state.activeTab!.request
        ..name = 'List orders'
        ..url = 'https://api.example.com/orders'
        ..bearerToken = 'tok';
      state.saveActiveTo(col);
      state.duplicateRequest(col, col.requests.single);
      state.renameCollection(col, 'Shop API');
      state.deleteRequest(col, col.requests.last);
      col.variables.add(KV(key: 'base', value: 'https://api.example.com'));
      state.updateCollections();

      final env = state.addEnvironment('Dev');
      env.variables.add(KV(key: 'token', value: 's', secret: true));
      state.updateEnvironment();
      state.setActiveEnvironment(env.id);

      state.mergeGlobals([KV(key: 'region', value: 'eu')]);
      state.updateGlobals();

      state.addImported([secretCollection()], [secretEnvironment()]);
      state.addToCollection(col, [
        CollectionModel(
          name: 'More',
          requests: [RequestModel(name: 'Ping')],
        ),
      ]);
      state.trustCollection(state.collectionById('col-1')!);
      buildWorkspaceJson(state.collections, state.environments);

      state.updateSettings(AppSettings(hoverHelp: false));
      state.newTab();
      state.closeTab(0);
      state.clearHistory();

      state.deleteCollection(state.collectionById('col-1')!);
      state.deleteEnvironment(env);

      // The Dhiva Cloud panel's own actions, signed out.
      await state.cloud.setCollectionSync(col.id, true);
      await state.cloud.setGlobalsSync(true);
      await state.cloud.syncNow();
      await state.cloud.signOut();
      expect(state.cloud.settings.hasSelection, isFalse);
      expect(await state.cloud.setServer('cloud.example.org'), isNull);

      await state.flushPending();
      state.dispose();

      // The next start, offline as ever.
      final again = await start();
      expect(again.collections.map((c) => c.name), contains('Shop API'));
      expect(again.cloud.hasClient, isFalse);
      await again.flushPending();
      again.dispose();
    });
    expect(touches, isEmpty);
    // The cloud's settings file holds the server address and no secret;
    // nothing else of the cloud's was written, and the keychain holds no
    // session.
    final files = Directory(
      '${tmp.path}/apiworkbench',
    ).listSync().map((e) => e.uri.pathSegments.last).toSet();
    expect(files, isNot(contains('cloud-sync.json')));
    expect(keychain.items.keys.where((k) => k.contains('cloud')), isEmpty);
  });

  test('a fresh install does not even write the cloud settings file', () async {
    await guarded(() async {
      final state = await start();
      state.addCollection('Shop');
      await state.flushPending();
      state.dispose();
    });
    expect(touches, isEmpty);
    expect(
      File('${tmp.path}/apiworkbench/${CloudSettings.fileName}').existsSync(),
      isFalse,
    );
  });

  testWidgets('the app and its Settings show no sign-in prompt and reach '
      'nothing', (tester) async {
    // flutter_test answers every HTTP request with 400; record instead.
    final previous = HttpOverrides.current;
    HttpOverrides.global = _RecordingHttp((t) => touches.add(t));
    addTearDown(() => HttpOverrides.global = previous);
    // A phone, where the workspace menu holds Settings.
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    late AppState state;
    await tester.runAsync(() async => state = await start());
    await tester.pumpWidget(ApiWorkbenchApp(state: state));
    await tester.pumpAndSettle();
    // No wall, banner, badge or nag anywhere on the main screen.
    expect(find.textContaining('Sign in'), findsNothing);
    expect(find.textContaining('Dhiva Cloud'), findsNothing);

    await tester.tap(find.byTooltip('Workspace menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings…'));
    await tester.pumpAndSettle();
    final signIn = find.text('Sign in…');
    await tester.scrollUntilVisible(
      signIn,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('Dhiva Cloud'), findsOneWidget);
    expect(find.text('Sync now'), findsNothing);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(state.cloud.hasClient, isFalse);
    expect(touches, isEmpty);
    await tester.runAsync(state.flushPending);
  });
}

/// Every `dart:io` HTTP connection records a touch and fails.
class _RecordingHttp extends HttpOverrides {
  _RecordingHttp(this.record);

  final void Function(String touch) record;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionFactory = (url, proxyHost, proxyPort) {
      record('dart:io HTTP connection to $url');
      throw TestFailure('HTTP connection while signed out: $url');
    };
    return client;
  }
}
