import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/flows/flow_model.dart';
import 'package:api_workbench/services/scripting/script_trust.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:api_workbench/theme.dart';
import 'package:api_workbench/ui/protocols/flow_tab.dart';
import 'package:api_workbench/ui/protocols/protocol_view.dart';
import 'package:api_workbench/ui/runner_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/flow_servers.dart';

/// The Flow tab, Run flow, and flows in the runner screen.
void main() {
  late FlowWsServer ws;
  late Directory dir;

  // Widget tests mock HttpClient; these talk to a real local server.
  setUp(() => HttpOverrides.global = null);

  Future<(AppState, RequestTab)> pump(
    WidgetTester tester,
    RequestModel request, {
    Size size = const Size(1000, 1400),
    Widget Function(RequestTab tab)? body,
    String? collectionId,
    void Function(AppState state)? before,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late AppState state;
    await tester.runAsync(() async {
      ws = await FlowWsServer.start();
      dir = await Directory.systemTemp.createTemp('aw_flow_ui_');
      state = AppState(storage: Storage(overrideDir: dir));
      while (!state.loaded) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    before?.call(state);
    state.newTab(request, collectionId);
    final tab = state.activeTab!;
    addTearDown(() async {
      (tab.session as TabSession?)?.close();
      await tester.runAsync(() async {
        await ws.close();
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          // A write may still be landing; the folder is in the temp dir.
        }
      });
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: buildTheme(),
          home: Scaffold(body: body?.call(tab) ?? FlowTab(tab: tab)),
        ),
      ),
    );
    await tester.pump();
    return (state, tab);
  }

  /// Lets real sockets and timers run until [done] holds.
  Future<void> settle(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump();
  }

  RequestModel wsRequest(List<FlowStep> steps) {
    final r = RequestModel(
      name: 'Ticker',
      kind: RequestKind.websocket,
      url: 'ws://127.0.0.1:0/ws',
    );
    FlowConfig(steps: steps).saveTo(r);
    return r;
  }

  testWidgets('adds, edits, reorders and removes steps', (tester) async {
    final (_, tab) = await pump(tester, wsRequest([]));
    expect(find.textContaining('No steps yet'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Send'));
    await tester.pump();
    await tester.enterText(find.widgetWithText(TextField, 'Message'), 'ping');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Expect'));
    await tester.pump();
    expect(find.text('Check'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Captures'), findsOneWidget);
    // SSE-only and gRPC-only pieces are not offered for WebSocket.
    expect(find.widgetWithText(TextField, 'Event name'), findsNothing);
    expect(find.widgetWithText(OutlinedButton, 'Expect status'), findsNothing);

    var flow = FlowConfig.of(tab.request);
    expect(flow.steps.map((s) => s.kind), [
      FlowStepKind.send,
      FlowStepKind.expect,
    ]);
    expect(flow.steps.first.text, 'ping');
    expect(tab.dirty, isTrue);

    // Typing a time limit digit by digit is not fought by the minimum.
    await tester.enterText(
      find.widgetWithText(TextField, 'Time limit (ms)'),
      '5',
    );
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, 'Time limit (ms)'),
      '5000',
    );
    await tester.pump();
    expect(FlowConfig.of(tab.request).timeoutMs, 5000);
    expect(find.widgetWithText(TextField, '5000'), findsOneWidget);

    // Move the expect step up, then remove it.
    await tester.tap(find.byIcon(Icons.arrow_upward).last);
    await tester.pump();
    flow = FlowConfig.of(tab.request);
    expect(flow.steps.first.kind, FlowStepKind.expect);
    await tester.tap(find.byIcon(Icons.delete_outline).first);
    await tester.pump();
    flow = FlowConfig.of(tab.request);
    expect(flow.steps.single.kind, FlowStepKind.send);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Run flow shows each step and the transcript', (tester) async {
    late RequestTab tab;
    (_, tab) = await pump(tester, wsRequest([]));
    tab.request.url = ws.url;
    FlowConfig(
      steps: [
        FlowStep(kind: FlowStepKind.send, text: 'ping'),
        FlowStep(
          kind: FlowStepKind.expect,
          match: FlowMatch.equals,
          value: 'pong',
          timeoutMs: 3000,
        ),
        FlowStep(
          kind: FlowStepKind.expect,
          match: FlowMatch.equals,
          value: 'never',
          timeoutMs: 200,
        ),
      ],
    ).saveTo(tab.request);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: tester.element(find.byType(FlowTab)).read<AppState>(),
        child: MaterialApp(
          theme: buildTheme(),
          home: Scaffold(
            body: FlowTab(key: UniqueKey(), tab: tab),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Run flow'));
    await tester.pump();
    await settle(tester, () => tab.flowRun != null);
    expect(tab.flowRun, isNotNull);
    expect(find.text('Failed: 2/3 steps passed'), findsOneWidget);
    expect(find.textContaining('Matched message #'), findsOneWidget);
    expect(
      find.textContaining('No matching message within 200 ms'),
      findsOneWidget,
    );
    expect(find.textContaining('Transcript ('), findsOneWidget);
    expect(find.textContaining('↓ pong'), findsOneWidget);
    expect(tester.takeException(), isNull);
    // dart:io's WebSocket close handshake keeps a 5 s timer.
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('fits a 320 px phone', (tester) async {
    await pump(
      tester,
      wsRequest([
        FlowStep(kind: FlowStepKind.send, text: '{"op":"subscribe"}'),
        FlowStep(
          kind: FlowStepKind.expect,
          match: FlowMatch.jsonEquals,
          path: 'data.items[0].id',
          value: '7',
          captures: {'id': 'data.items[0].id'},
        ),
        FlowStep(kind: FlowStepKind.wait),
        FlowStep(kind: FlowStepKind.close),
      ]),
      size: const Size(320, 640),
    );
    await tester.drag(find.byType(ListView).first, const Offset(0, -600));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('the editors have Flow and Scripts tabs', (tester) async {
    for (final kind in [RequestKind.websocket, RequestKind.sse]) {
      final r = RequestModel(kind: kind, url: 'http://127.0.0.1:1/');
      FlowConfig(steps: [FlowStep(kind: FlowStepKind.wait)]).saveTo(r);
      await pump(tester, r, body: (tab) => ProtocolEditor(tab: tab));
      expect(find.text('Flow (1)'), findsOneWidget);
      expect(find.text('Scripts'), findsOneWidget);
      await tester.tap(find.text('Flow (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Run flow'), findsOneWidget);
      if (kind == RequestKind.sse) {
        expect(find.widgetWithText(OutlinedButton, 'Send'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('scripts of an imported collection need consent first', (
    tester,
  ) async {
    final col = CollectionModel(name: 'Imported')..untrusted = true;
    final req = wsRequest([])..testScript = "pm.test('t', () => {});";
    col.requests.add(req);
    var asked = 0;
    late RequestTab tab;
    (_, tab) = await pump(
      tester,
      req,
      collectionId: col.id,
      before: (state) {
        state.collections.add(col);
        state.askScriptConsent = (_) async {
          asked++;
          return ScriptConsent.cancel;
        };
      },
    );
    await tester.tap(find.text('Run flow'));
    await tester.pump();
    await settle(tester, () => asked > 0);
    final state = tester.element(find.byType(FlowTab)).read<AppState>();
    expect(state.scripts, isNotNull);
    expect(asked, 1);
    expect(tab.flowRun, isNull, reason: 'cancelled: nothing ran');
    expect(tab.flowRunning, isFalse);
  });

  testWidgets('the runner lists each step of a flow', (tester) async {
    late RequestTab tab;
    (_, tab) = await pump(tester, wsRequest([]));
    final req = tab.request.clone()
      ..url = ws.url
      ..name = 'Ping flow';
    FlowConfig(
      steps: [
        FlowStep(kind: FlowStepKind.send, text: 'ping'),
        FlowStep(
          kind: FlowStepKind.expect,
          match: FlowMatch.equals,
          value: 'pong',
        ),
      ],
    ).saveTo(req);
    final state = tester.element(find.byType(FlowTab)).read<AppState>();
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: buildTheme(),
          home: RunnerScreen(
            title: 'Realtime',
            requests: [
              req,
              RequestModel(name: 'Chat', kind: RequestKind.socketio, url: 'x'),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('Run'));
    await tester.pump();
    await settle(
      tester,
      () => find.textContaining('Showing 2 of 2').evaluate().isNotEmpty,
    );
    expect(find.text('WS'), findsOneWidget);
    expect(find.textContaining('2/2 steps passed'), findsOneWidget);
    await tester.tap(find.text('Ping flow'));
    await tester.pumpAndSettle();
    expect(find.textContaining('✓ 1. Send "ping"'), findsOneWidget);
    expect(
      find.textContaining('✓ 2. Expect message equal to "pong"'),
      findsOneWidget,
    );
    await tester.tap(find.text('Chat'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Socket.IO requests are not run'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 6));
  });
}
