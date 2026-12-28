// What the home screen tells the user about the data folder: a file that
// was set aside at start, and saves that are failing.
import 'dart:io';

import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/temp_dir.dart';

Future<(Directory, Storage, AppState)> _start(
  WidgetTester tester, {
  String? collectionsFile,
}) async {
  late Directory dir;
  late Storage storage;
  late AppState state;
  await tester.runAsync(() async {
    dir = await Directory.systemTemp.createTemp('aw_notices');
    if (collectionsFile != null) {
      final data = Directory('${dir.path}/apiworkbench')..createSync();
      File('${data.path}/collections.json').writeAsStringSync(collectionsFile);
    }
    storage = Storage(overrideDir: dir);
    state = AppState(storage: storage);
    while (!state.loaded) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
  addTearDown(() async {
    await tester.runAsync(() async {
      await state.flushPending();
      await deleteTempDir(dir);
    });
  });
  return (dir, storage, state);
}

Future<void> _pumpHome(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(theme: buildTheme(), home: const HomeScreen()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a damaged data file is kept, and named once at start', (
    tester,
  ) async {
    final (dir, _, state) = await _start(tester, collectionsFile: '{not json');
    expect(state.collections, isEmpty);
    expect(state.setAsideFiles, hasLength(1));
    final kept = state.setAsideFiles.single;
    expect(kept, startsWith('collections.json.damaged-'));
    expect(
      File('${dir.path}/apiworkbench/$kept').readAsStringSync(),
      '{not json',
    );

    await _pumpHome(tester, state);
    expect(find.text('Some saved data could not be read'), findsOneWidget);
    expect(find.text(kept), findsOneWidget);
    expect(find.text('${dir.path}/apiworkbench'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('Some saved data could not be read'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a file of the wrong shape is kept too', (tester) async {
    final (dir, _, state) = await _start(
      tester,
      collectionsFile: '{"collections": "not a list"}',
    );
    expect(state.collections, isEmpty);
    expect(state.setAsideFiles.single, startsWith('collections.json.damaged-'));
    expect(
      File(
        '${dir.path}/apiworkbench/${state.setAsideFiles.single}',
      ).existsSync(),
      isTrue,
    );
  });

  testWidgets('no dialog when the data folder is fine', (tester) async {
    final (_, _, state) = await _start(tester);
    await _pumpHome(tester, state);
    expect(find.text('Some saved data could not be read'), findsNothing);
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('a failing save shows a banner until saving works again', (
    tester,
  ) async {
    final (_, storage, state) = await _start(tester);
    await _pumpHome(tester, state);

    storage.saveError.value =
        'Could not save collections.json: No space left on device';
    await tester.pumpAndSettle();
    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(
      find.textContaining('Your changes are not being saved'),
      findsOneWidget,
    );
    expect(find.textContaining('No space left on device'), findsOneWidget);

    storage.saveError.value = null;
    await tester.pumpAndSettle();
    expect(find.byType(MaterialBanner), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
