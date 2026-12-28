// Fields of the request and protocol editors: they keep the focus when the
// keyboard makes their pane short, number fields are not rewritten while
// typing, and Save in the Save dialog waits until it can work.
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/grpc/grpc.dart';
import 'package:api_workbench/services/protocols/socketio_connection.dart';
import 'package:api_workbench/services/protocols/websocket_connection.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/protocols/protocol_view.dart';
import 'package:api_workbench/ui/request/scripts_tab.dart';
import 'package:api_workbench/ui/request_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/state_harness.dart';

void _size(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _pump(WidgetTester tester, AppState state, Widget body) async {
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(
        theme: buildTheme(),
        home: Scaffold(body: body),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Opens [request] in a new tab and shows its editor.
Future<RequestTab> _open(
  WidgetTester tester,
  StateHarness h,
  RequestModel request,
) async {
  h.state.newTab(request);
  final tab = h.state.activeTab!;
  addTearDown(() => (tab.session as TabSession?)?.close());
  await _pump(
    tester,
    h.state,
    request.kind == RequestKind.http
        ? RequestEditor(tab: tab)
        : ProtocolEditor(tab: tab),
  );
  return tab;
}

Future<void> _openTab(WidgetTester tester, String label) async {
  final t = find.descendant(
    of: find.byType(TabBar),
    matching: find.textContaining(label),
  );
  await tester.ensureVisible(t.first);
  await tester.tap(t.first);
  await tester.pumpAndSettle();
}

Finder _labelled(String label) => find.byWidgetPredicate(
  (w) => w is TextField && w.decoration?.labelText == label,
);

Finder _hinted(String start) => find.byWidgetPredicate(
  (w) => w is TextField && (w.decoration?.hintText ?? '').startsWith(start),
);

final _url = find.byWidgetPredicate(
  (w) => w is TextField && w.keyboardType == TextInputType.url,
);

String _text(WidgetTester tester, Finder field) =>
    tester.widget<TextField>(field).controller!.text;

/// Focuses [field], then opens a keyboard [keyboard] pixels tall. The field
/// must still be the same one, with the focus, once the pane is short, and
/// be back in its place when the keyboard closes.
Future<void> _expectFocusKept(
  WidgetTester tester,
  Finder field, {
  required double keyboard,
}) async {
  final editable = find.descendant(
    of: field,
    matching: find.byType(EditableText),
  );
  await tester.tap(field);
  await tester.pump();
  final before = tester.state<EditableTextState>(editable);
  final place = tester.getTopLeft(field);
  expect(before.widget.focusNode.hasFocus, isTrue);

  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(tester.view.resetViewInsets);
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  expect(tester.state<EditableTextState>(editable), same(before));
  expect(before.widget.focusNode.hasFocus, isTrue);

  // The short pane scrolls. Scrolled to its end, it must not stay shifted
  // once the keyboard closes and everything fits again.
  ScrollPosition? pane;
  tester.element(field).visitAncestorElements((e) {
    if (e is! StatefulElement || e.state is! ScrollableState) return true;
    final position = (e.state as ScrollableState).position;
    if (position.axis != Axis.vertical || position.maxScrollExtent <= 0) {
      return true;
    }
    pane = position;
    return false;
  });
  expect(pane, isNotNull, reason: 'the short pane should scroll');
  pane!.jumpTo(pane!.maxScrollExtent);
  await tester.pumpAndSettle();

  tester.view.resetViewInsets();
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  expect(tester.state<EditableTextState>(editable), same(before));
  expect(tester.getTopLeft(field), place);
}

void main() {
  group('the keyboard making a pane short keeps the field being typed in', () {
    testWidgets('request editor', (tester) async {
      _size(tester, const Size(390, 700));
      final h = StateHarness();
      await h.setUp(tester);
      await _open(tester, h, RequestModel(url: 'https://x.test'));
      await _expectFocusKept(tester, _url, keyboard: 450);
      await h.tearDown(tester);
    });

    testWidgets('GraphQL query', (tester) async {
      _size(tester, const Size(390, 700));
      final h = StateHarness();
      await h.setUp(tester);
      await _open(
        tester,
        h,
        RequestModel(url: 'https://x.test', bodyType: BodyType.graphql),
      );
      await _openTab(tester, 'Body');
      // The editor itself still fits; only the body pane becomes short.
      await _expectFocusKept(tester, _hinted('query Users'), keyboard: 250);
      await h.tearDown(tester);
    });

    testWidgets('scripts', (tester) async {
      _size(tester, const Size(390, 700));
      final h = StateHarness();
      await h.setUp(tester);
      await _pump(
        tester,
        h.state,
        ScriptsTab(request: RequestModel(), onChanged: () {}),
      );
      await _expectFocusKept(tester, find.byType(TextField), keyboard: 450);
      await h.tearDown(tester);
    });

    testWidgets('WebSocket editor', (tester) async {
      _size(tester, const Size(390, 700));
      final h = StateHarness();
      await h.setUp(tester);
      await _open(
        tester,
        h,
        RequestModel(kind: RequestKind.websocket, url: 'wss://x.test'),
      );
      await _expectFocusKept(tester, _url, keyboard: 450);
      await h.tearDown(tester);
    });

    testWidgets('gRPC editor', (tester) async {
      _size(tester, const Size(390, 700));
      final h = StateHarness();
      await h.setUp(tester);
      await _open(
        tester,
        h,
        RequestModel(
          kind: RequestKind.grpc,
          url: 'localhost:50051',
          protocolConfig: GrpcConfig(
            source: GrpcSchemaSource.protoFiles,
          ).toJson(),
        ),
      );
      await _expectFocusKept(tester, _url, keyboard: 250);
      await h.tearDown(tester);
    });
  });

  group('number fields', () {
    testWidgets('WebSocket waits take what is typed, and their minimum on '
        'leaving the field', (tester) async {
      _size(tester, const Size(1100, 900));
      final h = StateHarness();
      await h.setUp(tester);
      final tab = await _open(
        tester,
        h,
        RequestModel(
          kind: RequestKind.websocket,
          url: 'wss://x.test',
          protocolConfig: WebSocketSettings(autoReconnect: true).toJson(),
        ),
      );
      await _openTab(tester, 'Settings');
      final first = _labelled('First wait (ms)');
      int saved() =>
          WebSocketSettings.fromJson(tab.request.protocolConfig).backoffMs;

      // Select all and type 2000, one key at a time.
      for (final typed in ['2', '20', '200', '2000']) {
        await tester.enterText(first, typed);
        await tester.pump();
        expect(_text(tester, first), typed);
      }
      expect(saved(), 2000);

      // The field can be cleared, and a value under the minimum stays as
      // typed until the field is left.
      await tester.enterText(first, '');
      await tester.pump();
      expect(_text(tester, first), '');
      await tester.enterText(first, '7');
      await tester.pump();
      expect(_text(tester, first), '7');

      await tester.tap(_labelled('Longest wait (ms)'));
      await tester.pumpAndSettle();
      expect(_text(tester, first), '50');
      expect(saved(), 50);

      // Leaving a field that needs no correction is not an edit.
      tab.dirty = false;
      await tester.tap(first);
      await tester.pumpAndSettle();
      await tester.tap(_labelled('Longest wait (ms)'));
      await tester.pumpAndSettle();
      expect(tab.dirty, isFalse);
      await h.tearDown(tester);
    });

    testWidgets('the Socket.IO acknowledgement timeout can be cleared and '
        'retyped', (tester) async {
      _size(tester, const Size(1100, 900));
      final h = StateHarness();
      await h.setUp(tester);
      final tab = await _open(
        tester,
        h,
        RequestModel(kind: RequestKind.socketio, url: 'http://x.test'),
      );
      await _openTab(tester, 'Handshake');
      final ack = _labelled('Acknowledgement timeout (s)');
      await tester.ensureVisible(ack);
      expect(_text(tester, ack), '10');

      await tester.enterText(ack, '');
      await tester.pump();
      expect(_text(tester, ack), '');
      await tester.enterText(ack, '5');
      await tester.pump();
      expect(_text(tester, ack), '5');
      expect(
        SocketIoSettings.fromJson(tab.request.protocolConfig).ackTimeoutSec,
        5,
      );

      // Left empty, it shows the shortest timeout, which is what is used.
      await tester.enterText(ack, '');
      await tester.pump();
      await tester.tap(_labelled('Auth payload (JSON)'));
      await tester.pumpAndSettle();
      expect(_text(tester, ack), '1');
      await h.tearDown(tester);
    });
  });

  group('Save request dialog', () {
    Future<void> openSaveDialog(WidgetTester tester) async {
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save to collection…'));
      await tester.pumpAndSettle();
      expect(find.text('Save request'), findsOneWidget);
    }

    final save = find.widgetWithText(FilledButton, 'Save');

    testWidgets('without collections Save waits for a new name', (
      tester,
    ) async {
      _size(tester, const Size(1100, 900));
      final h = StateHarness();
      await h.setUp(tester);
      final tab = await _open(tester, h, RequestModel(url: 'https://x.test'));
      h.state.touchActive();
      await openSaveDialog(tester);

      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await tester.tap(save, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('Save request'), findsOneWidget); // still open

      await tester.enterText(_labelled('New collection name'), '  ');
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await tester.enterText(_labelled('New collection name'), 'Shop');
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(h.state.collections.single.name, 'Shop');
      expect(tab.dirty, isFalse);
      await h.tearDown(tester);
    });

    testWidgets('a tab whose collection was deleted can be saved again', (
      tester,
    ) async {
      _size(tester, const Size(1100, 900));
      final h = StateHarness();
      await h.setUp(tester);
      final gone = h.state.addCollection('Gone');
      final kept = h.state.addCollection('Kept');
      final tab = await _open(tester, h, RequestModel(url: 'https://x.test'));
      h.state.saveActiveTo(gone);
      h.state.deleteCollection(gone);
      h.state.touchActive();
      await tester.pumpAndSettle();

      await openSaveDialog(tester);
      expect(tester.takeException(), isNull);
      // The list starts on a collection that exists, so Save works.
      expect(find.text('Kept'), findsOneWidget);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(kept.requests.single.id, tab.request.id);
      expect(tab.sourceCollectionId, kept.id);
      expect(tab.dirty, isFalse);
      await h.tearDown(tester);
    });
  });
}
