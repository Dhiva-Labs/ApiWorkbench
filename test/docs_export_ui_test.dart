import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/collection_docs_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/state_harness.dart';

const _spec = '''
{"openapi":"3.0.0","info":{"title":"Pets <b>API</b>","version":"1"},
 "servers":[{"url":"https://pets.example.com"}],
 "paths":{"/pets":{"get":{"summary":"List pets","tags":["pets"],
   "responses":{"200":{"description":"ok"}}}}}}
''';

CollectionModel _collection() => CollectionModel(
  name: 'Shop API',
  requests: [
    RequestModel(name: 'Health', url: '{{baseUrl}}/health'),
    RequestModel(
      name: 'Pay',
      method: 'POST',
      url: '{{baseUrl}}/pay',
      auth: AuthConfig(type: AuthType.bearer, bearerToken: 'tok-secret-1234'),
    ),
  ],
);

class _Fake {
  final saved = <String, List<int>>{};
  String? directory;
  ({String name, String text})? spec;

  DocsExportIO get io => DocsExportIO(
    saveFile: (name, bytes) async {
      saved[name] = bytes;
      return '/chosen/$name';
    },
    pickDirectory: () async => directory,
    pickSpec: () async => spec,
  );
}

Future<void> _open(
  WidgetTester tester,
  StateHarness h,
  _Fake fake, {
  Size size = const Size(1100, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    opener(
      buildTheme(),
      (ctx) => exportCollectionDocs(ctx, h.state, _collection(), io: fake.io),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

/// Taps [finder], bringing it into view first (the dialog scrolls).
Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _export(WidgetTester tester) async {
  await _tap(tester, find.text('Export'));
  // Generation and file work finish on the real event loop.
  for (var i = 0; i < 40; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('offers the formats, languages and an OpenAPI source', (
    tester,
  ) async {
    final h = StateHarness();
    await h.setUp(tester);
    await _open(tester, h, _Fake());
    for (final t in [
      'HTML page',
      'Markdown',
      'Site (folder)',
      'Site (.zip)',
      'Shop API',
      'An OpenAPI file...',
      'Code samples',
      'Default',
      'All',
      'None',
    ]) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.textContaining('6 of 19 languages'), findsOneWidget);
    await _tap(tester, find.text('All'));
    expect(find.textContaining('19 of 19 languages'), findsOneWidget);
    await _tap(tester, find.text('None'));
    expect(find.textContaining('0 of 19 languages'), findsOneWidget);
    await h.tearDown(tester);
  });

  for (final size in const [Size(1100, 900), Size(320, 640)]) {
    testWidgets('the dialog fits at ${size.width.toInt()} px', (tester) async {
      final h = StateHarness();
      await h.setUp(tester);
      await _open(tester, h, _Fake(), size: size);
      expect(tester.takeException(), isNull);
      await h.tearDown(tester);
    });
  }

  testWidgets('saves a single HTML page with samples and masked secrets', (
    tester,
  ) async {
    final h = StateHarness();
    await h.setUp(tester);
    final fake = _Fake();
    await _open(tester, h, fake);
    await _export(tester);
    expect(fake.saved.keys, ['shop-api-docs.html']);
    final html = utf8.decode(fake.saved.values.single);
    expect(html, contains('<!doctype html>'));
    expect(html, contains('data-lang="curl"'));
    expect(html, contains('{{baseUrl}}/pay'));
    expect(html, isNot(contains('tok-secret-1234')));
    expect(find.textContaining('/chosen/shop-api-docs.html'), findsOneWidget);
    await h.tearDown(tester);
  });

  testWidgets('Markdown and a .zip site are saved under their names', (
    tester,
  ) async {
    final h = StateHarness();
    await h.setUp(tester);
    final fake = _Fake();
    await _open(tester, h, fake);
    await _tap(tester, find.text('Markdown'));
    await _tap(tester, find.text('None'));
    await _export(tester);
    expect(fake.saved.keys, ['shop-api-docs.md']);
    expect(
      utf8.decode(fake.saved.values.single),
      isNot(contains('Code samples')),
    );

    fake.saved.clear();
    await tester.pumpAndSettle(const Duration(seconds: 10));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('Site (.zip)'));
    await _export(tester);
    expect(fake.saved.keys, ['shop-api-docs.zip']);
    final bytes = fake.saved.values.single;
    expect(bytes.take(4), [0x50, 0x4b, 0x03, 0x04]);
    expect(
      utf8.decode(bytes, allowMalformed: true),
      contains('shop-api-docs/index.html'),
    );
    await h.tearDown(tester);
  });

  testWidgets('a site folder is written and its path shown', (tester) async {
    final h = StateHarness();
    await h.setUp(tester);
    final parent = await tester.runAsync(
      () => Directory.systemTemp.createTemp('awdocsui'),
    );
    addTearDown(() => parent!.deleteSync(recursive: true));
    final fake = _Fake()..directory = parent!.path;
    await _open(tester, h, fake);
    await _tap(tester, find.text('Site (folder)'));
    await _export(tester);
    final sep = Platform.pathSeparator;
    final out = '${parent.path}${sep}shop-api-docs';
    expect(File('$out${sep}index.html').existsSync(), isTrue);
    expect(File('$out${sep}style.css').existsSync(), isTrue);
    expect(Directory(out).listSync().length, greaterThan(4));
    expect(find.textContaining('$out${sep}index.html'), findsOneWidget);
    await h.tearDown(tester);
  });

  testWidgets('docs from an OpenAPI file use a temporary collection', (
    tester,
  ) async {
    final h = StateHarness();
    await h.setUp(tester);
    final fake = _Fake()..spec = (name: 'pets.json', text: _spec);
    await _open(tester, h, fake);
    await _tap(tester, find.text('An OpenAPI file...'));
    expect(find.text('pets.json'), findsOneWidget);
    expect(
      find.textContaining('Nothing is added to your workspace'),
      findsOneWidget,
    );
    final before = h.state.collections.length;
    await _export(tester);
    expect(fake.saved.keys.single, startsWith('pets'));
    final html = utf8.decode(fake.saved.values.single);
    expect(html, contains('List pets'));
    expect(html, isNot(contains('<b>API</b>')));
    expect(h.state.collections.length, before, reason: 'not saved');
    await h.tearDown(tester);
  });

  testWidgets('a bad OpenAPI file shows why and exports nothing', (
    tester,
  ) async {
    final h = StateHarness();
    await h.setUp(tester);
    final fake = _Fake()..spec = (name: 'bad.json', text: '[1,2,3]');
    await _open(tester, h, fake);
    await _tap(tester, find.text('An OpenAPI file...'));
    expect(find.textContaining('not an OpenAPI'), findsOneWidget);
    expect(find.text('bad.json'), findsNothing);
    expect(fake.saved, isEmpty);
    await h.tearDown(tester);
  });

  testWidgets('cancelling the folder picker writes nothing', (tester) async {
    final h = StateHarness();
    await h.setUp(tester);
    final fake = _Fake();
    await _open(tester, h, fake);
    await _tap(tester, find.text('Site (folder)'));
    await _export(tester);
    expect(fake.saved, isEmpty);
    expect(find.byType(SnackBar), findsNothing);
    await h.tearDown(tester);
  });
}
