import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:api_workbench/services/cloud/keychain_token_store.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/cloud_mail.dart';
import 'support/fake_keychain.dart';
import 'support/secret_fixtures.dart';
import 'support/temp_dir.dart';

/// Against a real Dhiva Cloud server, which this test does not start:
///
///     DHIVA_CLOUD_TEST_URL=http://127.0.0.1:8795 \
///     DHIVA_CLOUD_TEST_MAIL_LOG=/path/to/that-server.log \
///       flutter test test/cloud_real_server_test.dart
///
/// Each run signs up a fresh account with a unique email.
final Uri? server = () {
  final raw = Platform.environment['DHIVA_CLOUD_TEST_URL'];
  return raw == null || raw.isEmpty ? null : Uri.parse(raw);
}();

/// Plays the person at the dashboard in a browser: signs up, confirms the
/// address from the mailed link, then approves
/// the app on the consent screen, sending the session cookie and the
/// dashboard's own Origin as a browser would.
class Dashboard {
  Dashboard(this.base);

  final Uri base;
  final _http = http.Client();
  String? _cookie;
  late String workspaceId;

  Map<String, String> get _headers => {
    'content-type': 'application/json',
    'origin': base.origin,
    'cookie': ?_cookie,
  };

  Future<void> signUp() async {
    final n = Random.secure().nextInt(1 << 32).toRadixString(36);
    final email = 'aw-${DateTime.now().microsecondsSinceEpoch}-$n@example.com';
    final r = await _http.post(
      base.resolve('/v1/auth/signup'),
      headers: _headers,
      body: jsonEncode({
        'email': email,
        'password': 'correct horse battery',
        'name': 'ApiWorkbench test',
      }),
    );
    expect(r.statusCode, 201, reason: r.body);
    _cookie = sessionCookie(r.headers['set-cookie'] ?? '');
    final me = jsonDecode(r.body) as Map<String, Object?>;
    workspaceId = ((me['workspaces'] as List).first as Map)['id'] as String;
    await _confirm(email);
  }

  /// Opens the confirmation link mailed at sign-up with this browser's
  /// session, which confirms the address and keeps the password; until
  /// then the account cannot approve an app.
  Future<void> _confirm(String email) async {
    final token = await mailedConfirmation(email);
    final response = await _http.post(
      base.resolve('/v1/auth/verify-email'),
      headers: _headers,
      body: jsonEncode({'token': token}),
    );
    if (response.statusCode != 204) {
      throw StateError('verify-email: ${response.statusCode} ${response.body}');
    }
  }

  Future<void> consent(Uri authorizeUrl) async {
    final q = authorizeUrl.queryParameters;
    final r = await _http.post(
      base.resolve('/v1/oauth/authorize'),
      headers: _headers,
      body: jsonEncode({
        'client_id': q['client_id'],
        'redirect_uri': q['redirect_uri'],
        'state': q['state'],
        'code_challenge': q['code_challenge'],
        'code_challenge_method': q['code_challenge_method'],
        'device_name': q['device_name'],
        if (q['scope'] != null) 'scope': q['scope'],
        'decision': 'allow',
      }),
    );
    expect(r.statusCode, 200, reason: r.body);
    final to = (jsonDecode(r.body) as Map)['redirect_to'] as String;
    final browser = HttpClient();
    try {
      await (await browser.getUrl(
        Uri.parse(to),
      )).close().then((x) => x.drain<void>());
    } finally {
      browser.close(force: true);
    }
  }

  /// A document as the dashboard reads it.
  Future<Map<String, Object?>?> doc(String kind, String id) async {
    final r = await _http.get(
      base.resolve('/v1/workspaces/$workspaceId/docs/$kind/$id'),
      headers: _headers,
    );
    return r.statusCode == 200
        ? jsonDecode(r.body) as Map<String, Object?>
        : null;
  }

  void close() => _http.close();
}

Future<void> until(Future<bool> Function() done, {required String what}) async {
  final end = DateTime.now().add(const Duration(seconds: 30));
  while (!await done()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

class Device {
  final keychain = FakeKeychain();
  late Directory dir;
  late AppState state;

  Future<void> open(Dashboard dashboard) async {
    dir = await Directory.systemTemp.createTemp('aw_cloud_real');
    state = AppState(
      storage: Storage(overrideDir: dir, keychain: keychain),
    );
    while (!state.loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await state.cloud.init();
    expect(await state.cloud.setServer('$server'), isNull);
    state.cloud.openBrowser = (url) => unawaited(dashboard.consent(url));
  }

  Future<void> close() async {
    await state.flushPending();
    state.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await deleteTempDir(dir);
  }
}

void main() {
  test(
    'sign in, sync one collection without secrets, receive it on a second '
    'device, sign out',
    () async {
      final dashboard = Dashboard(server!);
      addTearDown(dashboard.close);
      await dashboard.signUp();

      final a = Device();
      await a.open(dashboard);
      addTearDown(a.close);
      a.state
        ..putCollection(secretCollection())
        ..addCollection('Not synced');
      await a.state.cloud.signIn();
      expect(a.state.cloud.isSignedIn, isTrue, reason: a.state.cloud.error);
      expect(a.keychain.items[KeychainTokenStore.key], isNotNull);
      expect(a.state.cloud.settings.workspaceId, dashboard.workspaceId);
      // Signed in, nothing on: nothing in the workspace.
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(await dashboard.doc('aw.collection', 'col-1'), isNull);

      await a.state.cloud.setCollectionSync('col-1', true);
      Map<String, Object?>? doc;
      await until(
        () async =>
            (doc = await dashboard.doc('aw.collection', 'col-1')) != null,
        what: 'the collection to reach the server',
      );
      final text = jsonEncode(doc);
      for (final s in fixtureSecrets) {
        expect(text, isNot(contains(s)), reason: '$s reached the server');
      }
      expect(text, contains('https://api.example.com/orders'));

      final b = Device();
      await b.open(dashboard);
      addTearDown(b.close);
      await b.state.cloud.signIn();
      expect(b.state.cloud.isSignedIn, isTrue, reason: b.state.cloud.error);
      await b.state.cloud.setReceive(true);
      await until(
        () async => b.state.collectionById('col-1') != null,
        what: 'the second device to receive it',
      );
      expect(b.state.collections.map((c) => c.name), ['Orders']);
      expect(b.state.collectionById('col-1')!.auth.bearerToken, '');

      a.state.renameCollection(a.state.collectionById('col-1')!, 'Orders v2');
      await until(
        () async => b.state.collectionById('col-1')?.name == 'Orders v2',
        what: 'the rename to reach the second device',
      );

      await a.state.cloud.signOut();
      await b.state.cloud.signOut();
      expect(a.keychain.items.containsKey(KeychainTokenStore.key), isFalse);
      expect(
        a.state.collectionById('col-1')!.auth.bearerToken,
        'col-bearer-0001',
      );
      expect(b.state.collectionById('col-1')!.name, 'Orders v2');
    },
    skip: cloudSkipReason(server) ?? false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
