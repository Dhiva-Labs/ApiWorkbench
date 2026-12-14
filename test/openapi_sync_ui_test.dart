import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/openapi_import.dart';
import 'package:api_workbench/services/openapi_sync.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/import_dialog.dart';
import 'package:api_workbench/ui/openapi_sync_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/state_harness.dart';

const v1 = '''
openapi: 3.0.3
info: {title: Shop, version: "1"}
servers: [{url: https://api.shop.test}]
paths:
  /pets:
    get:
      operationId: listPets
      parameters:
        - {name: limit, in: query, schema: {type: integer, default: 10}}
      responses: {"200": {description: ok}}
  /stores:
    get:
      operationId: listStores
      responses: {"200": {description: ok}}
  /owners:
    get:
      operationId: listOwners
      responses: {"200": {description: ok}}
  /legacy:
    get:
      operationId: legacy
      responses: {"200": {description: ok}}
''';

final v2 = v1
    .replaceFirst(
      '      responses: {"200": {description: ok}}\n  /stores:',
      '        - {name: sort, in: query, schema: {type: string}}\n'
          '      responses: {"200": {description: ok}}\n  /stores:',
    )
    .replaceFirst(
      '      operationId: listStores\n',
      '      operationId: listStores\n      description: All stores.\n',
    )
    .replaceFirst(
      '  /legacy:\n    get:\n      operationId: legacy\n'
          '      responses: {"200": {description: ok}}\n',
      '  /orders:\n    post:\n      operationId: createOrder\n'
          '      responses: {"201": {description: ok}}\n',
    );

void main() {
  late HttpServer server;
  late StateHarness h;

  setUp(() {
    h = StateHarness();
  });

  testWidgets('sync from a URL: preview, keep an edit, apply with history', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Widget tests answer every HTTP request with 400; this one talks to a
    // real local server.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    await h.setUp(tester);
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.headers.contentType = ContentType.parse('text/yaml');
        req.response.write(v2);
        await req.response.close();
      });
    });
    addTearDown(() => tester.runAsync(() => server.close(force: true)));
    final url = Uri.parse('http://127.0.0.1:${server.port}/openapi.yaml');

    final state = h.state;
    state.settings.network.proxyMode = ProxyMode.none;
    final c = importOpenApi(v1).collections.single;
    stampOpenApiSource(c, url: url, sha256: 'old');
    state.addImported([c], const []);
    // An edit of the user's own: kept by the sync.
    final owners = c.requests.firstWhere((r) => r.name == 'listStores');
    owners.headers.add(KV(key: 'X-Mine', value: '1'));
    state.updateCollections();
    await h.drain(tester);
    final ids = {for (final r in c.requests) r.name: r.id};

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: opener(
          buildTheme(),
          (ctx) => showOpenApiSyncDialog(ctx, state, c),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Imported from $url'), findsOneWidget);
    expect(find.text('Choose the updated file…'), findsOneWidget);

    await tester.tap(find.text('Fetch'));
    for (var i = 0; i < 100 && find.text('Apply').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.text('Added (1)'), findsOneWidget);
    expect(find.text('Changed (1)'), findsOneWidget);
    expect(find.text('Edited here since the import (1)'), findsOneWidget);
    expect(find.text('No longer in the document (1)'), findsOneWidget);
    expect(find.text('Kept as you edited it'), findsOneWidget);
    expect(find.text('Query params'), findsOneWidget);
    expect(find.text('moves to "Removed from spec"'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Apply').last);
    for (var i = 0; i < 100 && find.text('Back').evaluate().isNotEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.textContaining('1 request added'), findsOneWidget);
    expect(
      find.textContaining('1 request kept because you edited'),
      findsOneWidget,
    );

    final list = c.requests.firstWhere((r) => r.name == 'listPets');
    expect(list.id, ids['listPets']);
    expect(list.params.map((p) => p.key), ['limit', 'sort']);
    expect(owners.description, isEmpty, reason: 'edited, so kept');
    expect(owners.headers.single.key, 'X-Mine');
    expect(
      c.requests.firstWhere((r) => r.name == 'legacy').folder,
      removedFromSpecFolder,
    );
    expect(c.requests.any((r) => r.name == 'createOrder'), isTrue);
    final source = OpenApiSource.of(c)!;
    expect(source.url, '$url');
    expect(source.sha256, isNot('old'));

    // The state before the sync is in Version history.
    final snaps = (await tester.runAsync(
      () => state.collectionHistory.snapshots(c.id),
    ))!;
    expect(
      snaps.any(
        (s) =>
            s.toCollection().requests.any((r) => r.name == 'legacy') &&
            !s.toCollection().requests.any((r) => r.name == 'createOrder'),
      ),
      isTrue,
    );
    final saved = await h.saved(tester);
    expect(
      OpenApiSource.of(saved.single)!.requests.length,
      saved.single.requests.length - 1,
      reason: 'all but the removed one are tracked',
    );
    await h.tearDown(tester);
  });

  testWidgets('import from a URL records the source; re-reading does not '
      'fetch again', (tester) async {
    tester.view.physicalSize = const Size(1100, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    await h.setUp(tester);
    var hits = 0;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        hits++;
        req.response.headers.contentType = ContentType.parse('text/yaml');
        req.response.write(v1);
        await req.response.close();
      });
    });
    addTearDown(() => tester.runAsync(() => server.close(force: true)));
    final url = 'http://127.0.0.1:${server.port}/openapi.yaml';
    final state = h.state;
    state.settings.network.proxyMode = ProxyMode.none;

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: opener(buildTheme(), (ctx) => showImportDialog(ctx)),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OpenAPI from a URL…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'file:///etc/passwd');
    await tester.tap(find.widgetWithText(FilledButton, 'Fetch'));
    await tester.pumpAndSettle();
    expect(find.text('Enter an http:// or https:// address.'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, url);
    await tester.tap(find.widgetWithText(FilledButton, 'Fetch'));
    for (
      var i = 0;
      i < 100 && find.textContaining('Ready to import').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(
      find.textContaining('Ready to import · OpenAPI 3.0'),
      findsOneWidget,
    );
    expect(find.textContaining('Shop — 4 requests'), findsOneWidget);
    expect(hits, 1);

    // Changing the HAR option reads everything again, from memory.
    await tester.tap(find.text('Skip static assets (images, fonts, CSS, JS)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Shop — 4 requests'), findsOneWidget);
    expect(hits, 1);

    await tester.tap(find.widgetWithText(FilledButton, 'Import').last);
    await tester.pumpAndSettle();
    final c = state.collections.single;
    final source = OpenApiSource.of(c)!;
    expect(source.url, url);
    expect(source.sha256, hasLength(64));
    expect(source.requests, hasLength(4));
    await h.tearDown(tester);
  });

  testWidgets('a fetch error is shown and nothing changes', (tester) async {
    tester.view.physicalSize = const Size(1100, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await h.setUp(tester);
    final state = h.state;
    final c = importOpenApi(v1).collections.single;
    state.addImported([c], const []);
    final before = c.toJson().toString();

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: opener(
          buildTheme(),
          (ctx) => showOpenApiSyncDialog(ctx, state, c),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Imported from pasted text'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'ftp://example.test/x');
    await tester.tap(find.text('Fetch'));
    await tester.pumpAndSettle();
    expect(find.text('Enter an http:// or https:// address.'), findsOneWidget);
    expect(c.toJson().toString(), before);
    await h.tearDown(tester);
  });
}
