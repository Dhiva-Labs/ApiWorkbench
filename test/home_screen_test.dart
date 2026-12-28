// The home screen around the editor: closing tabs that have unsaved edits,
// Back with unsaved tabs, the screen for data that cannot be read, a short
// editor area, the phone layout after Send and the Mac shortcuts.
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/home_screen.dart';
import 'package:api_workbench/ui/request_editor.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/state_harness.dart';
import 'support/temp_dir.dart';

const _desktop = Size(1280, 800);
const _phone = Size(390, 844);

void _size(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _pumpHome(WidgetTester tester, AppState state) async {
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(theme: buildTheme(), home: const HomeScreen()),
    ),
  );
  await tester.pumpAndSettle();
}

/// A second tab with unsaved edits, next to the one the app starts with.
RequestTab _unsavedDraft(AppState state) {
  state.newTab(RequestModel(name: 'Draft', url: 'https://draft.test'));
  state.touchActive();
  return state.activeTab!;
}

final _close = find.byTooltip('Close (Ctrl+W)');
final _question = find.text('Close without saving?');
final _urlField = find.byWidgetPredicate(
  (w) => w is TextField && w.keyboardType == TextInputType.url,
);

Future<void> _press(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
  LogicalKeyboardKey key,
) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

/// Counts the times the app asked the system to leave.
List<String> _watchExits(WidgetTester tester) {
  final exits = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'SystemNavigator.pop') exits.add(call.method);
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return exits;
}

void main() {
  group('closing a tab', () {
    testWidgets('a tab without unsaved edits closes at once', (tester) async {
      _size(tester, _desktop);
      final h = StateHarness();
      await h.setUp(tester);
      h.state.newTab(RequestModel(name: 'Second'));
      await _pumpHome(tester, h.state);

      await tester.tap(_close.last);
      await tester.pumpAndSettle();
      expect(_question, findsNothing);
      expect(h.state.tabs, hasLength(1));
      await h.tearDown(tester);
    });

    testWidgets('unsaved edits ask first: Cancel keeps, Discard closes', (
      tester,
    ) async {
      _size(tester, _desktop);
      final h = StateHarness();
      await h.setUp(tester);
      final draft = _unsavedDraft(h.state);
      h.state.selectTab(0); // the question is about the tab being closed
      await _pumpHome(tester, h.state);

      await tester.tap(_close.last);
      await tester.pumpAndSettle();
      expect(_question, findsOneWidget);
      expect(find.textContaining('https://draft.test'), findsWidgets);
      expect(h.state.activeTab, draft); // shown behind the question

      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(h.state.tabs, contains(draft));
      expect(draft.dirty, isTrue);

      await tester.tap(_close.last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OutlinedButton, 'Discard'));
      await tester.pumpAndSettle();
      expect(h.state.tabs, isNot(contains(draft)));
      expect(h.state.tabs, hasLength(1));
      await h.tearDown(tester);
    });

    testWidgets('Ctrl+W asks too, and Save saves before closing', (
      tester,
    ) async {
      _size(tester, _desktop);
      final h = StateHarness();
      await h.setUp(tester);
      final col = h.state.addCollection('API');
      col.requests.add(RequestModel(name: 'Users', url: 'https://x.test/a'));
      h.state.openRequest(col.requests.single, collectionId: col.id);
      final tab = h.state.activeTab!;
      tab.request.url = 'https://x.test/changed';
      h.state.touchActive();
      await _pumpHome(tester, h.state);

      await _press(tester, LogicalKeyboardKey.control, LogicalKeyboardKey.keyW);
      expect(_question, findsOneWidget);
      expect(h.state.tabs, contains(tab));

      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      expect(col.requests.single.url, 'https://x.test/changed');
      expect(h.state.tabs, isNot(contains(tab)));
      expect(find.text('Saved to "API"'), findsOneWidget);
      await h.tearDown(tester);
    });

    testWidgets('Save for a request without a collection asks where', (
      tester,
    ) async {
      _size(tester, _desktop);
      final h = StateHarness();
      await h.setUp(tester);
      final draft = _unsavedDraft(h.state);
      await _pumpHome(tester, h.state);

      // Cancelling the choice of a collection leaves the tab open.
      await tester.tap(_close.last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      expect(find.text('Save request'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(h.state.tabs, contains(draft));
      expect(draft.dirty, isTrue);

      // With no collection yet, Save waits for the name of a new one.
      await tester.tap(_close.last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      final save = find.widgetWithText(FilledButton, 'Save');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await tester.enterText(
        find.widgetWithText(TextField, 'New collection name'),
        'Shop',
      );
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(h.state.collections.single.name, 'Shop');
      expect(h.state.collections.single.requests.single.name, 'Draft');
      expect(h.state.tabs, isNot(contains(draft)));
      await h.tearDown(tester);
    });
  });

  group('Back', () {
    testWidgets('leaves at once when nothing is unsaved', (tester) async {
      _size(tester, _phone);
      final exits = _watchExits(tester);
      final h = StateHarness();
      await h.setUp(tester);
      await _pumpHome(tester, h.state);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_question, findsNothing);
      expect(exits, hasLength(1));
      await h.tearDown(tester);
    });

    testWidgets('asks about each unsaved tab before leaving', (tester) async {
      _size(tester, _phone);
      final exits = _watchExits(tester);
      final h = StateHarness();
      await h.setUp(tester);
      final draft = _unsavedDraft(h.state);
      await _pumpHome(tester, h.state);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_question, findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(exits, isEmpty);
      expect(h.state.tabs, contains(draft));

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(OutlinedButton, 'Discard'));
      await tester.pumpAndSettle();
      expect(exits, hasLength(1));
      await h.tearDown(tester);
    });

    testWidgets('still closes the drawer first', (tester) async {
      _size(tester, _phone);
      final exits = _watchExits(tester);
      final h = StateHarness();
      await h.setUp(tester);
      _unsavedDraft(h.state);
      await _pumpHome(tester, h.state);

      await tester.tap(find.byTooltip('Open navigation menu'));
      await tester.pumpAndSettle();
      expect(find.byType(Drawer), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(Drawer), findsNothing);
      expect(_question, findsNothing);
      expect(exits, isEmpty);

      // Opening a request from the drawer closes it as well, as before.
      final col = h.state.addCollection('API');
      col.requests.add(RequestModel(name: 'Users', url: 'https://x.test'));
      h.state.updateCollections();
      await tester.tap(find.byTooltip('Open navigation menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('API'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Users'));
      await tester.pumpAndSettle();
      expect(find.byType(Drawer), findsNothing);
      expect(_question, findsNothing);
      expect(h.state.activeTab!.request.name, 'Users');
      await h.tearDown(tester);
    });
  });

  testWidgets('a replaced request shows in the open editor', (tester) async {
    _size(tester, _desktop);
    final h = StateHarness();
    await h.setUp(tester);
    final col = h.state.addCollection('API');
    col.requests.add(
      RequestModel(id: 'r1', name: 'Users', url: 'https://old.test/users'),
    );
    h.state.openRequest(col.requests.single, collectionId: col.id);
    final tab = h.state.activeTab!;
    await _pumpHome(tester, h.state);
    expect(
      tester.widget<TextField>(_urlField).controller!.text,
      'https://old.test/users',
    );

    // A restored version or a sync swaps the tab's request for another.
    h.state.mergeWorkspace([
      CollectionModel(
        id: col.id,
        name: 'API',
        requests: [
          RequestModel(id: 'r1', name: 'Users', url: 'https://new.test/users'),
        ],
      ),
    ], const []);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(_urlField).controller!.text,
      'https://new.test/users',
    );

    // Typing continues from the new text instead of bringing the old back.
    await tester.enterText(_urlField, 'https://new.test/users?page=2');
    expect(tab.request.url, 'https://new.test/users?page=2');
    await h.tearDown(tester);
  });

  testWidgets('data that cannot be read shows why, where, and Retry', (
    tester,
  ) async {
    _size(tester, _desktop);
    late Directory dir;
    late _FailingStorage storage;
    late AppState state;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('aw_load_failed');
      // Damaged files are set aside by Storage; this is a folder that
      // cannot be read at all.
      storage = _FailingStorage(overrideDir: dir);
      state = AppState(storage: storage);
      for (var i = 0; i < 1500 && state.loadError == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(state.loaded, isFalse);
    await _pumpHome(tester, state);

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Your saved data could not be opened'), findsOneWidget);
    expect(find.textContaining('were not changed'), findsOneWidget);
    expect(find.text('${dir.path}/apiworkbench'), findsOneWidget);

    storage.fail = false;
    await tester.tap(find.text('Retry'));
    for (var i = 0; i < 1500 && !state.loaded; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text('Send'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await state.flushPending();
      await deleteTempDir(dir);
    });
  });

  testWidgets('a very short editor area is laid out, not an error', (
    tester,
  ) async {
    _size(tester, const Size(1280, 1000));
    final h = StateHarness();
    await h.setUp(tester);
    await _pumpHome(tester, h.state);
    await tester.tap(find.text('Console'));
    await tester.pumpAndSettle();
    // A tall console, then the keyboard of a tablet: under 249 px are left
    // for the editor and the response together.
    final handles = find.byWidgetPredicate(
      (w) => '${w.runtimeType}' == '_SplitHandle',
    );
    await tester.drag(handles.last, const Offset(0, -230));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final editor = tester.getSize(find.byType(RequestEditor));
    expect(editor.height, lessThan(120));
    expect(_urlField, findsOneWidget);
    await h.tearDown(tester);
  });

  testWidgets('phone: Send shows the Response page', (tester) async {
    _size(tester, _phone);
    final h = StateHarness();
    await h.setUp(tester);
    final tab = h.state.activeTab!;
    await _pumpHome(tester, h.state);
    expect(_urlField, findsOneWidget);

    tab.loading = true; // what Send does first
    h.state.notifyRefresh();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Sending request…'), findsOneWidget);
    expect(_urlField, findsNothing);

    // Going back to the request while it loads is not undone.
    await tester.tap(find.text('Request'));
    await tester.pump();
    h.state.notifyRefresh();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_urlField, findsOneWidget);

    tab.loading = false;
    tab.response = ResponseData(statusCode: 200, statusMessage: 'OK');
    h.state.notifyRefresh();
    await tester.pumpAndSettle();
    expect(_urlField, findsOneWidget);

    tab.loading = true; // the next Send
    h.state.notifyRefresh();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Sending request…'), findsOneWidget);

    tab.loading = false;
    h.state.notifyRefresh();
    await tester.pumpAndSettle();
    await h.tearDown(tester);
  });

  testWidgets('Mac: the shortcuts work with Cmd as well as Ctrl', (
    tester,
  ) async {
    _size(tester, _desktop);
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final h = StateHarness();
      await h.setUp(tester);
      await _pumpHome(tester, h.state);
      expect(h.state.tabs, hasLength(1));

      const cmd = LogicalKeyboardKey.metaLeft;
      await _press(tester, cmd, LogicalKeyboardKey.keyT);
      expect(h.state.tabs, hasLength(2));
      await _press(tester, LogicalKeyboardKey.control, LogicalKeyboardKey.keyT);
      expect(h.state.tabs, hasLength(3));
      await _press(tester, cmd, LogicalKeyboardKey.keyW);
      expect(h.state.tabs, hasLength(2));
      await h.tearDown(tester);
    } finally {
      // Cleared before the test ends, as the binding requires.
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('elsewhere Cmd is not a shortcut key', (tester) async {
    _size(tester, _desktop);
    final h = StateHarness();
    await h.setUp(tester);
    await _pumpHome(tester, h.state);

    await _press(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyT);
    expect(h.state.tabs, hasLength(1));
    await _press(tester, LogicalKeyboardKey.control, LogicalKeyboardKey.keyT);
    expect(h.state.tabs, hasLength(2));
    await h.tearDown(tester);
  });
}

/// A data folder that cannot be read until [fail] is cleared.
class _FailingStorage extends Storage {
  _FailingStorage({super.overrideDir});

  bool fail = true;

  @override
  Future<List<CollectionModel>> loadCollections() async {
    if (fail) throw const FileSystemException('Permission denied');
    return super.loadCollections();
  }
}
