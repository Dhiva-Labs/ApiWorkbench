import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/openapi_contract.dart';
import 'package:api_workbench/services/openapi_sync.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/request/tests_tab.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/state_harness.dart';
import 'support/test_fonts.dart';

const _sizes = {'phone': Size(320, 640), 'desktop': Size(1100, 900)};

void main() {
  setUpAll(loadRoboto);

  final h = StateHarness();

  void size(WidgetTester tester, Size s) {
    tester.view.physicalSize = s;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  /// Lets file reads finish (they run on the real event loop) until
  /// [finder] shows.
  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(finder, findsWidgets);
  }

  Widget host(AppState state, Widget child) => ChangeNotifierProvider.value(
    value: state,
    child: MaterialApp(
      theme: buildTheme(),
      home: Scaffold(body: child),
    ),
  );

  RequestModel request() => RequestModel(
    name: 'Pets',
    url: 'https://api.test/pets',
    assertions: [
      AssertionModel(kind: AssertKind.bodyMatches, expected: r'"id":\s*\d+'),
      AssertionModel(
        kind: AssertKind.jsonType,
        target: 'data',
        expected: 'array',
      ),
      AssertionModel(
        kind: AssertKind.arrayLengthAtLeast,
        target: 'data',
        expected: '1',
      ),
      AssertionModel(
        kind: AssertKind.headerMatches,
        target: 'Cache-Control',
        expected: 'max-age',
      ),
      AssertionModel(
        kind: AssertKind.jsonSchema,
        expected: '{"type": "object"}',
      ),
      AssertionModel(kind: AssertKind.matchesSpec),
    ],
  );

  for (final e in _sizes.entries) {
    testWidgets('the tests editor fits a ${e.key}', (tester) async {
      size(tester, e.value);
      await h.setUp(tester);
      final c = h.state.addCollection('Pets');
      final r = request();
      var changes = 0;
      await tester.pumpWidget(
        host(
          h.state,
          TestsTab(request: r, onChanged: () => changes++, collectionId: c.id),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      // Kinds, the type menu and the schema box.
      expect(find.text('Body matches pattern'), findsOneWidget);
      expect(find.text('JSON field type is'), findsOneWidget);
      expect(find.text('array'), findsOneWidget);
      expect(find.text('Array length at least'), findsOneWidget);
      expect(find.text('Header matches pattern'), findsOneWidget);
      expect(find.text('JSON schema'), findsOneWidget);

      // A schema that does not parse says so under the box.
      await tester.enterText(
        find.widgetWithText(TextFormField, 'JSON schema'),
        '{"type": ',
      );
      await tester.pump();
      expect(find.textContaining('JSON'), findsWidgets);
      expect(r.assertions[4].expected, '{"type": ');
      expect(changes, greaterThan(0));

      // The spec test: no spec yet, so it offers to choose a file.
      await tester.scrollUntilVisible(
        find.text('Add test'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await waitFor(tester, find.text('Choose spec file…'));
      expect(
        find.textContaining('was not imported from an OpenAPI spec'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await h.tearDown(tester);
    });
  }

  testWidgets('the spec test names the imported spec it uses', (tester) async {
    size(tester, _sizes['desktop']!);
    await h.setUp(tester);
    final c = h.state.addCollection('Pets');
    final sha = 'c' * 64;
    stampOpenApiSource(c, fileName: 'petstore.yaml', sha256: sha);
    await tester.runAsync(
      () => h.state.specs.keep(
        sha,
        OpenApiContract.parse(
          'openapi: 3.1.0\ninfo: {title: P, version: "1"}\npaths: {}\n',
        ).doc,
      ),
    );
    await tester.pumpWidget(
      host(
        h.state,
        TestsTab(
          request: RequestModel(
            assertions: [AssertionModel(kind: AssertKind.matchesSpec)],
          ),
          onChanged: () {},
          collectionId: c.id,
        ),
      ),
    );
    await waitFor(tester, find.text('Checks against petstore.yaml'));
    expect(find.text('Choose spec file…'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await h.tearDown(tester);
  });

  testWidgets('switching the kind shows the fields it needs', (tester) async {
    size(tester, _sizes['desktop']!);
    await h.setUp(tester);
    final r = RequestModel(assertions: [AssertionModel()]);
    await tester.pumpWidget(
      host(h.state, TestsTab(request: r, onChanged: () {})),
    );
    await tester.tap(find.byType(DropdownButtonFormField<AssertKind>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Header exists').last);
    await tester.pumpAndSettle();
    expect(r.assertions.single.kind, AssertKind.headerExists);
    expect(find.text('Header name'), findsOneWidget);
    expect(find.text('Expected value'), findsNothing);

    // Without a collection there is no spec, and nothing to choose.
    await tester.tap(find.byType(DropdownButtonFormField<AssertKind>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Matches the OpenAPI spec').last);
    await tester.pumpAndSettle();
    await waitFor(tester, find.textContaining('not saved in a collection'));
    expect(find.text('Choose spec file…'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await h.tearDown(tester);
  });
}
