// The side panel: the collection tree, its search box, and the dialogs
// that edit an environment's or a collection's variables.
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/sidebar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/state_harness.dart';

void _size(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// The panel as the phone drawer shows it (with its own section switcher),
/// or fixed to [section] as on desktop.
Future<void> _pump(
  WidgetTester tester,
  AppState state, {
  SidebarSection? section,
}) async {
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(
        theme: buildTheme(),
        home: Scaffold(body: Sidebar(section: section)),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _search = find.byWidgetPredicate(
  (w) => w is TextField && (w.decoration?.hintText ?? '').startsWith('Search'),
);

String _searchText(WidgetTester tester) =>
    tester.widget<TextField>(_search).controller!.text;

void main() {
  testWidgets('the search box keeps its text across sections', (tester) async {
    _size(tester, const Size(400, 800));
    final h = StateHarness();
    await h.setUp(tester);
    final c = h.state.addCollection('API');
    c.requests.addAll([
      RequestModel(name: 'List users', url: 'https://x.test/users'),
      RequestModel(name: 'List orders', url: 'https://x.test/orders'),
    ]);
    h.state.addEnvironment('Dev');
    await _pump(tester, h.state);

    await tester.enterText(_search, 'orders');
    await tester.pumpAndSettle();
    expect(find.text('List orders'), findsOneWidget);
    expect(find.text('List users'), findsNothing);

    // Environments has no search box; coming back, the box still shows the
    // text the list is filtered by.
    await tester.tap(find.byTooltip('Environments'));
    await tester.pumpAndSettle();
    expect(_search, findsNothing);
    await tester.tap(find.byTooltip('Collections'));
    await tester.pumpAndSettle();
    expect(_searchText(tester), 'orders');
    expect(find.text('List users'), findsNothing);

    await tester.enterText(_search, '');
    await tester.pumpAndSettle();
    expect(find.text('API'), findsOneWidget);
    await h.tearDown(tester);
  });

  testWidgets('deleting an environment asks first', (tester) async {
    _size(tester, const Size(1000, 800));
    final h = StateHarness();
    await h.setUp(tester);
    final env = h.state.addEnvironment('Dev');
    env.variables.add(KV(key: 'baseUrl', value: 'https://dev.test'));
    await _pump(tester, h.state, section: SidebarSection.environments);

    await tester.tap(find.byTooltip('Edit this environment\'s variables'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete this environment'));
    await tester.pumpAndSettle();
    expect(find.text('Delete "Dev"?'), findsOneWidget);
    expect(find.textContaining('its 1 variable.'), findsOneWidget);
    expect(h.state.environments, [env]);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(h.state.environments, [env]);
    expect(find.byTooltip('Delete this environment'), findsOneWidget);

    await tester.tap(find.byTooltip('Delete this environment'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(h.state.environments, isEmpty);
    expect(find.byTooltip('Delete this environment'), findsNothing);
    await h.tearDown(tester);
  });

  group('variables dialogs save after a pause, and when they close', () {
    testWidgets('an environment', (tester) async {
      _size(tester, const Size(1000, 800));
      final h = StateHarness();
      await h.setUp(tester);
      final env = h.state.addEnvironment('Dev');
      env.variables.add(KV(key: 'baseUrl', value: 'https://dev.test'));
      await _pump(tester, h.state, section: SidebarSection.environments);
      await tester.tap(find.byTooltip('Edit this environment\'s variables'));
      await tester.pumpAndSettle();
      var saves = 0;
      h.state.addListener(() => saves++);

      // Typing does not save on every keystroke...
      for (final text in ['h', 'ht', 'http://localhost']) {
        await tester.enterText(find.byKey(const Key('var.0.initial')), text);
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(env.variables.single.value, 'http://localhost');
      expect(saves, 0);
      // ...but once, after a pause.
      await tester.pump(const Duration(milliseconds: 400));
      expect(saves, 1);

      // An edit made just before closing is saved by closing.
      await tester.enterText(find.byKey(const Key('var.0.initial')), 'last');
      await tester.tap(find.widgetWithText(FilledButton, 'Done'));
      await tester.pumpAndSettle();
      expect(saves, 2);
      await h.drain(tester);
      final stored = await tester.runAsync(h.storage.loadEnvironments);
      expect(stored!.$1.single.variables.single.value, 'last');
      await h.tearDown(tester);
    });

    testWidgets('a collection', (tester) async {
      _size(tester, const Size(1000, 800));
      final h = StateHarness();
      await h.setUp(tester);
      final c = h.state.addCollection('API');
      c.variables.add(KV(key: 'baseUrl', value: 'https://api.test'));
      await _pump(tester, h.state, section: SidebarSection.collections);
      await tester.tap(find.byTooltip('Collection actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Variables'));
      await tester.pumpAndSettle();
      var saves = 0;
      h.state.addListener(() => saves++);

      await tester.enterText(find.byKey(const Key('var.0.initial')), 'a');
      await tester.enterText(find.byKey(const Key('var.0.initial')), 'ab');
      expect(saves, 0);
      await tester.tap(find.widgetWithText(FilledButton, 'Done'));
      await tester.pumpAndSettle();
      expect(saves, 1);
      expect((await h.saved(tester)).single.variables.single.value, 'ab');
      await h.tearDown(tester);
    });
  });

  group('collection tree', () {
    /// 40 folders of 50 requests each, plus two at the top level.
    CollectionModel big(AppState state) {
      final c = state.addCollection('Big API');
      for (var f = 0; f < 40; f++) {
        for (var r = 0; r < 50; r++) {
          c.requests.add(
            RequestModel(
              name: 'Request $f-$r',
              url: 'https://x.test/$f/$r',
              folder: f.isEven ? 'Group $f' : 'Group ${f - 1}/Sub $f',
            ),
          );
        }
      }
      c.requests.addAll([
        RequestModel(name: 'Ping', method: 'GET'),
        RequestModel(name: 'Remove', method: 'DELETE'),
      ]);
      state.updateCollections();
      return c;
    }

    testWidgets('builds only the rows in view', (tester) async {
      _size(tester, const Size(400, 800));
      final h = StateHarness();
      await h.setUp(tester);
      big(h.state);
      await _pump(tester, h.state, section: SidebarSection.collections);
      await tester.tap(find.text('Big API'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Group 0'));
      await tester.pumpAndSettle();

      // 74 rows are open; the list asks for them as they scroll into view
      // instead of being handed every row up front.
      final list = tester.widget<ListView>(find.byType(ListView));
      expect(list.childrenDelegate, isA<SliverChildBuilderDelegate>());
      expect(list.childrenDelegate.estimatedChildCount, 1 + 20 + 50 + 1 + 2);
      expect(find.text('Request 0-0'), findsOneWidget);
      expect(find.text('Ping'), findsNothing); // far below the fold
      await h.tearDown(tester);
    });

    testWidgets('looks and behaves as before', (tester) async {
      _size(tester, const Size(400, 3000));
      final h = StateHarness();
      await h.setUp(tester);
      final c = big(h.state);
      await _pump(tester, h.state, section: SidebarSection.collections);

      // Closed: just the collection and its request count.
      expect(find.text('Big API'), findsOneWidget);
      expect(find.text('2002'), findsOneWidget);
      expect(find.text('Group 0'), findsNothing);

      // Open: folders first as they come, then loose requests; a folder's
      // count includes its subfolders.
      await tester.tap(find.text('Big API'));
      await tester.pumpAndSettle();
      expect(find.text('Group 0'), findsOneWidget);
      expect(find.text('100'), findsNWidgets(20));
      expect(find.text('Ping'), findsOneWidget);
      expect(find.text('DEL'), findsOneWidget);
      expect(find.text('Request 0-0'), findsNothing);
      double top(String label) => tester.getTopLeft(find.text(label)).dy;
      expect(top('Group 0'), lessThan(top('Group 2')));
      expect(top('Group 38'), lessThan(top('Ping')));

      // A folder opens in place: its requests, then its subfolder.
      await tester.tap(find.text('Group 0'));
      await tester.pumpAndSettle();
      expect(top('Request 0-0'), lessThan(top('Request 0-49')));
      expect(top('Request 0-49'), lessThan(top('Sub 1')));
      expect(top('Sub 1'), lessThan(top('Group 2')));
      expect(find.text('50'), findsOneWidget); // Sub 1
      // Rows are evenly spaced: a 44 px touch row and 1 px above and below.
      expect(top('Request 0-1') - top('Request 0-0'), 46);

      // Opening a request selects its row and opens a tab.
      await tester.tap(find.text('Request 0-3'));
      await tester.pumpAndSettle();
      expect(h.state.activeTab!.request.name, 'Request 0-3');
      expect(h.state.activeTab!.sourceCollectionId, c.id);

      // The folder menu still runs the folder with its subfolders.
      await tester.tap(find.byTooltip('Folder actions').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Run folder'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Big API › Group 0'), findsWidgets);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // A search opens everything that matches and hides the rest.
      await tester.enterText(
        find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == 'Search requests',
        ),
        'request 39-4',
      );
      await tester.pumpAndSettle();
      expect(find.text('Group 38'), findsOneWidget);
      expect(find.text('Sub 39'), findsOneWidget);
      expect(find.textContaining('Request 39-4'), findsNWidgets(11));
      expect(find.text('Group 0'), findsNothing);
      expect(find.text('Ping'), findsNothing);
      await h.tearDown(tester);
    });
  });
}
