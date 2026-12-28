import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/mock_server_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/state_harness.dart';

CollectionModel _shop() => CollectionModel(
  name: 'Shop',
  requests: [
    RequestModel(
      name: 'List items',
      url: '{{baseUrl}}/items',
      examples: [
        ResponseExample(
          name: 'All',
          headers: [KV(key: 'Content-Type', value: 'application/json')],
          body: '[{"id":1}]',
        ),
        ResponseExample(name: 'Down', statusCode: 503, body: 'down'),
      ],
    ),
    RequestModel(
      name: 'Get item',
      url: '{{baseUrl}}/items/:id',
      examples: [
        ResponseExample(name: 'Found', body: r'{"id":"{{$path.id}}"}'),
      ],
    ),
    RequestModel(name: 'No example', url: '{{baseUrl}}/none'),
  ],
);

Widget _app(AppState state, {String? collectionId}) =>
    ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(
        theme: buildTheme(),
        home: MockServerScreen(collectionId: collectionId),
      ),
    );

Future<void> _settle(WidgetTester tester, bool Function() until) async {
  for (var i = 0; i < 300 && !until(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }
  await tester.pump(const Duration(milliseconds: 300));
}

/// Calls the mock from the real event loop. The server's handler runs in
/// the test's fake zone, so the frames are pumped while the answer is
/// awaited (awaiting it inside one runAsync would wait forever).
Future<({int status, String body})> _get(
  WidgetTester tester,
  String url,
) async {
  ({int status, String body})? out;
  Object? failed;
  await tester.runAsync(() async {
    final client = HttpClient();
    () async {
      try {
        final res = await (await client.getUrl(Uri.parse(url))).close();
        final body = await utf8.decodeStream(res);
        out = (status: res.statusCode, body: body);
      } catch (e) {
        failed = e;
      } finally {
        client.close(force: true);
      }
    }();
  });
  for (var i = 0; i < 1500 && out == null && failed == null; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  if (failed != null) fail('GET $url failed: $failed');
  if (out == null) fail('GET $url got no answer');
  return out!;
}

void main() {
  // The test binding answers every HttpClient call with 400; these tests
  // call the real mock server.
  setUp(() => HttpOverrides.global = null);

  for (final size in const [Size(1200, 800), Size(390, 780)]) {
    final phone = size.width < 600;
    testWidgets('starts, lists routes, logs requests and stops '
        '(${phone ? 'phone' : 'desktop'})', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final h = StateHarness();
      await h.setUp(tester);
      addTearDown(() => h.tearDown(tester));
      final c = _shop();
      h.state.collections.add(c);
      // A free port, so tests never collide with a real server.
      h.state.settings.mock.port = 0;

      await tester.pumpWidget(_app(h.state, collectionId: c.id));
      await tester.pump();
      expect(find.text('Mock server'), findsOneWidget);
      expect(find.text('/items'), findsOneWidget);
      expect(find.text('/items/:id'), findsOneWidget);
      expect(find.text('200 All  ·  503 Down'), findsOneWidget);
      expect(find.text('2 routes, 3 examples'), findsOneWidget);
      expect(find.textContaining('1 left out'), findsOneWidget);
      expect(find.textContaining('Stopped.'), findsOneWidget);

      await tester.tap(find.text('Start'));
      await _settle(tester, () => h.state.mock.running);
      expect(h.state.mock.running, isTrue);
      final url = h.state.mock.localUrl;
      expect(find.text(url), findsOneWidget);
      expect(find.text('Stop'), findsOneWidget);

      final all = await _get(tester, '$url/items');
      expect(all.status, 200);
      expect(all.body, '[{"id":1}]');
      expect((await _get(tester, '$url/items/9')).body, '{"id":"9"}');
      expect((await _get(tester, '$url/nope')).status, 404);
      await _settle(tester, () => h.state.mock.activity.value > 0);

      if (phone) {
        await tester.tap(find.text('Requests'));
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(find.text('3 answered, 1 without a route'), findsOneWidget);
      expect(find.text('/items/9'), findsOneWidget);
      expect(find.textContaining('Found'), findsWidgets);
      expect(find.textContaining('no route'), findsOneWidget);

      // An example added while it runs is served without a restart.
      c.requests.last.examples.add(ResponseExample(name: 'Now', body: 'here'));
      h.state.notifyRefresh();
      await tester.pump();
      expect((await _get(tester, '$url/none')).body, 'here');

      await tester.tap(find.text('Stop'));
      await _settle(tester, () => !h.state.mock.running);
      expect(h.state.mock.running, isFalse);
      expect(find.text('Start'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a collection without examples explains what to do', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = StateHarness();
    await h.setUp(tester);
    addTearDown(() => h.tearDown(tester));
    h.state.collections.add(
      CollectionModel(
        name: 'Empty',
        requests: [RequestModel(name: 'a', url: 'http://x/a')],
      ),
    );
    await tester.pumpWidget(_app(h.state));
    await tester.pump();
    expect(
      find.text('This collection has no saved examples yet'),
      findsOneWidget,
    );
    expect(find.textContaining('Save as example'), findsOneWidget);
    final start = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Start'),
        matching: find.bySubtype<FilledButton>(),
      ),
    );
    expect(start.onPressed, isNull);
  });

  testWidgets('no collections at all says so', (tester) async {
    final h = StateHarness();
    await h.setUp(tester);
    addTearDown(() => h.tearDown(tester));
    await tester.pumpWidget(_app(h.state));
    await tester.pump();
    expect(
      find.textContaining('There is no collection to serve yet'),
      findsOneWidget,
    );
  });

  testWidgets('a port in use is explained and the choices are remembered', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = StateHarness();
    await h.setUp(tester);
    addTearDown(() => h.tearDown(tester));
    final c = _shop();
    h.state.collections.add(c);
    late ServerSocket taken;
    await tester.runAsync(() async {
      taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    });
    addTearDown(() => tester.runAsync(taken.close));

    await tester.pumpWidget(_app(h.state, collectionId: c.id));
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, 'Port'),
      '${taken.port}',
    );
    await tester.enterText(find.widgetWithText(TextField, 'Delay (ms)'), '25');
    await tester.tap(find.text('Start'));
    await _settle(tester, () => h.state.mock.error != null);
    expect(h.state.mock.running, isFalse);
    expect(find.textContaining('cannot be opened'), findsOneWidget);
    expect(h.state.settings.mock.port, taken.port);
    expect(h.state.settings.mock.delayMs, 25);
  });
}
