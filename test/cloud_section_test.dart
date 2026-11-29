import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/state/cloud_controller.dart';
import 'package:api_workbench/ui/settings/cloud_section.dart';
import 'package:dhiva_cloud/dhiva_cloud.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_keychain.dart';
import 'support/temp_dir.dart';

const server = 'https://cloud.dhivalabs.com';

StoredSession session() => StoredSession(
  baseUrl: server,
  clientId: 'apiworkbench',
  accessToken: 'access',
  refreshToken: 'refresh',
  accessExpiresAt: DateTime.utc(2099),
  scope: 'account:read workspace:read sync:read sync:write',
  account: const User(id: 'u1', email: 'ada@example.com', name: 'Ada'),
);

void main() {
  late Directory dir;
  late AppState state;
  late List<String> requests;

  /// A cloud client that already holds a session (as after a sign-in) and
  /// answers the workspace list.
  Future<DhivaCloud> signedInCloud(Uri url) async => DhivaCloud(
    DhivaCloudConfig(
      baseUrl: url,
      clientId: 'apiworkbench',
      deviceName: 'test',
      tokenStore: MemoryTokenStore(session()),
      syncStateStore: MemorySyncStateStore(),
      httpClient: MockClient((r) async {
        requests.add('${r.method} ${r.url.path}');
        if (r.url.path == '/v1/workspaces') {
          return http.Response(
            jsonEncode({
              'items': [
                {
                  'id': 'ws-1',
                  'org_id': 'o',
                  'slug': 'personal',
                  'name': 'Personal',
                  'role': 'admin',
                },
                {
                  'id': 'ws-2',
                  'org_id': 'o',
                  'slug': 'team',
                  'name': 'Team',
                  'role': 'viewer',
                },
              ],
              'next_cursor': null,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      }),
    ),
  );

  Future<void> setUpState(
    WidgetTester tester, {
    bool keychain = true,
    CloudClientFactory? clients,
  }) async {
    requests = [];
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('aw_cloud_ui');
      state = AppState(
        storage: Storage(
          overrideDir: dir,
          keychain: keychain ? FakeKeychain() : null,
        ),
        cloudClients: clients,
      );
      while (!state.loaded) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await state.cloud.init();
      state.addCollection('Shop API');
      state.addEnvironment('Staging');
      state.mergeGlobals([KV(key: 'region', value: 'eu')]);
    });
  }

  Future<void> pump(WidgetTester tester, {double width = 500}) async {
    tester.view.physicalSize = Size(width, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: DhivaCloudSection(state: state),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tearDownState(WidgetTester tester) async {
    await tester.runAsync(() async {
      await state.flushPending();
      state.dispose();
      await deleteTempDir(dir);
    });
  }

  testWidgets('signed out it shows only the explanation and Sign in', (
    tester,
  ) async {
    await setUpState(tester, clients: signedInCloud);
    await pump(tester);

    expect(find.textContaining('Optional. Sign in to sync'), findsOneWidget);
    expect(find.text(cloudUploadSummary), findsOneWidget);
    expect(find.textContaining('Server: $server'), findsOneWidget);
    final signIn = find.widgetWithText(FilledButton, 'Sign in…');
    expect(signIn, findsOneWidget);
    expect(tester.widget<FilledButton>(signIn).onPressed, isNotNull);
    // No account, workspace, choices or sync.
    expect(find.byType(Switch), findsNothing);
    expect(find.text('Sync now'), findsNothing);
    expect(find.text('Sign out'), findsNothing);
    expect(find.text('Shop API'), findsNothing);
    expect(find.byType(DropdownButtonFormField<String>), findsNothing);
    expect(state.cloud.hasClient, isFalse);
    expect(requests, isEmpty);
    expect(tester.takeException(), isNull);
    await tearDownState(tester);
  });

  testWidgets('a self-hosted address can be set while signed out', (
    tester,
  ) async {
    await setUpState(tester, clients: signedInCloud);
    await pump(tester);
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'http://cloud.lan');
    await tester.runAsync(() async {
      await tester.tap(find.text('Use'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Use an https address'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'sync.example.org/');
    await tester.runAsync(() async {
      await tester.tap(find.text('Use'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(state.cloud.settings.server, 'https://sync.example.org');
    expect(
      find.textContaining('Server: https://sync.example.org'),
      findsOneWidget,
    );
    expect(requests, isEmpty);
    await tearDownState(tester);
  });

  testWidgets('without a keychain, signing in is off and says why', (
    tester,
  ) async {
    await setUpState(tester, keychain: false);
    await pump(tester);
    final signIn = find.widgetWithText(FilledButton, 'Sign in…');
    expect(tester.widget<FilledButton>(signIn).onPressed, isNull);
    expect(find.textContaining('needs the system keychain'), findsOneWidget);
    await tearDownState(tester);
  });

  for (final width in [320.0, 500.0]) {
    testWidgets('signed in it shows the account, workspaces and choices, '
        'all off ($width px)', (tester) async {
      await setUpState(tester, clients: signedInCloud);
      await tester.runAsync(state.cloud.signIn);
      expect(state.cloud.isSignedIn, isTrue);
      await pump(tester, width: width);

      expect(find.text('Ada'), findsOneWidget);
      expect(find.text('ada@example.com'), findsOneWidget);
      expect(find.text('Sign out'), findsOneWidget);
      expect(find.text('Personal'), findsOneWidget);
      expect(find.text(cloudUploadSummary), findsOneWidget);
      for (final name in [
        'Shop API',
        'Staging',
        'Globals',
        'From other devices',
      ]) {
        expect(find.text(name), findsOneWidget);
      }
      final switches = tester.widgetList<Switch>(find.byType(Switch));
      expect(switches, hasLength(4));
      expect(switches.every((s) => !s.value), isTrue);
      expect(switches.every((s) => s.onChanged != null), isTrue);
      // Nothing on: nothing to sync, and sync has not started.
      final syncNow = find.widgetWithText(FilledButton, 'Sync now');
      expect(tester.widget<FilledButton>(syncNow).onPressed, isNull);
      expect(find.text('Turn an item on to start syncing.'), findsOneWidget);
      expect(state.cloud.isSyncOn, isFalse);
      expect(requests, ['GET /v1/workspaces']);
      expect(tester.takeException(), isNull);

      // Signing out leaves the data alone and the section signed out.
      await tester.runAsync(() async {
        await tester.tap(find.text('Sign out'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(find.byType(Switch), findsNothing);
      expect(find.text('Sign in…'), findsOneWidget);
      expect(state.collections.single.name, 'Shop API');
      expect(state.cloud.hasClient, isFalse);
      await tearDownState(tester);
    });
  }
}
