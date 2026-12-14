import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/executor.dart';
import 'package:api_workbench/services/flows/flow_engine.dart'
    show grpcStatusCode;
import 'package:api_workbench/services/flows/flow_match.dart';
import 'package:api_workbench/services/flows/flow_model.dart';
import 'package:api_workbench/services/grpc/grpc.dart';
import 'package:api_workbench/services/collection_diff.dart';
import 'package:api_workbench/services/collection_docs.dart';
import 'package:api_workbench/services/docs_site.dart';
import 'package:api_workbench/services/http_service.dart';
import 'package:api_workbench/services/postman_import.dart';
import 'package:api_workbench/services/workspace.dart';
import 'package:api_workbench/services/runner.dart';
import 'package:api_workbench/services/scripting/engine_factory.dart';
import 'package:api_workbench/services/scripting/script_engine.dart';
import 'package:api_workbench/services/scripting/script_trust.dart';
import 'package:api_workbench/services/var_scopes.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart' show Server;

import 'support/flow_servers.dart';
import 'support/grpc_echo.dart';

FlowStep send(String text, {FlowPayload as = FlowPayload.text}) =>
    FlowStep(kind: FlowStepKind.send, text: text, payload: as);

FlowStep expectMsg(
  FlowMatch match, {
  String value = '',
  String path = '',
  String event = '',
  int timeoutMs = 3000,
  Map<String, String>? captures,
}) => FlowStep(
  kind: FlowStepKind.expect,
  match: match,
  value: value,
  path: path,
  event: event,
  timeoutMs: timeoutMs,
  captures: captures,
);

RequestModel flowRequest(
  RequestKind kind,
  String url,
  List<FlowStep> steps, {
  int? timeoutMs,
  int? listenMs,
  Map<String, dynamic>? protocol,
}) {
  final r = RequestModel(
    kind: kind,
    name: '${kind.label} flow',
    url: url,
    protocolConfig: protocol,
  );
  FlowConfig(
    steps: steps,
    timeoutMs: timeoutMs ?? FlowConfig.defaultTimeoutMs,
    listenMs: listenMs ?? FlowConfig.defaultListenMs,
  ).saveTo(r);
  return r;
}

void main() {
  late HttpService http;
  late FlowWsServer ws;
  late FlowSseServer sse;
  late Server grpc;
  late DescriptorPool pool;

  setUpAll(() async {
    http = HttpService();
    ws = await FlowWsServer.start();
    sse = await FlowSseServer.start();
    pool = buildPool({'echo.proto': echoProto});
    grpc = Server.create(services: [EchoService(pool)]);
    await grpc.serve(address: InternetAddress.loopbackIPv4, port: 0);
  });

  tearDownAll(() async {
    await ws.close();
    await sse.close();
    await grpc.shutdown();
    http.dispose();
  });

  Future<ExecResult> run(
    RequestModel r, {
    VarScopes? scopes,
    RequestExecutor? executor,
  }) => (executor ?? RequestExecutor(http)).execute(
    r,
    ExecContext(
      scopes: scopes ?? VarScopes(),
      tabId: 'flow-test',
      record: false,
    ),
  );

  List<FlowStepState> states(ExecResult r) => [
    for (final s in r.flow!.steps) s.state,
  ];

  group('model', () {
    test('a flow round-trips through JSON and leaves defaults out', () {
      final r = flowRequest(RequestKind.websocket, 'ws://x', [
        send('{"a":1}', as: FlowPayload.json),
        expectMsg(
          FlowMatch.jsonEquals,
          path: 'a',
          value: '1',
          timeoutMs: 10000,
          captures: {'id': 'body.a'},
        ),
        FlowStep(kind: FlowStepKind.wait, ms: 250),
        FlowStep(kind: FlowStepKind.close),
      ], timeoutMs: 5000);
      final json = r.protocolConfig['flow'] as Map<String, dynamic>;
      expect(json['timeoutMs'], 5000);
      expect(json.containsKey('listenMs'), isFalse);
      final steps = json['steps'] as List;
      expect(steps[0], {'type': 'send', 'text': '{"a":1}', 'as': 'json'});
      expect(steps[1], {
        'type': 'expect',
        'match': 'jsonEquals',
        'value': '1',
        'path': 'a',
        'captures': {'id': 'body.a'},
      });
      expect(steps[2], {'type': 'wait', 'ms': 250});
      expect(steps[3], {'type': 'close'});

      // Through the request's own JSON, as workspaces and history save it.
      final back = FlowConfig.of(RequestModel.fromJson(r.toJson()));
      expect(back.timeoutMs, 5000);
      expect(back.steps.map((s) => s.kind), [
        FlowStepKind.send,
        FlowStepKind.expect,
        FlowStepKind.wait,
        FlowStepKind.close,
      ]);
      expect(back.steps[1].captures, {'id': 'body.a'});
      expect(back.steps[0].payload, FlowPayload.json);
    });

    test('an empty flow removes the key; other settings stay', () {
      final r = RequestModel(
        kind: RequestKind.websocket,
        protocolConfig: {'subprotocols': 'chat'},
      );
      FlowConfig(steps: [send('x')]).saveTo(r);
      expect(r.protocolConfig.keys, containsAll(['subprotocols', 'flow']));
      FlowConfig().saveTo(r);
      expect(r.protocolConfig, {'subprotocols': 'chat'});
    });

    test('saving gRPC settings keeps the flow', () {
      final r = RequestModel(kind: RequestKind.grpc);
      FlowConfig(steps: [send('{}')]).saveTo(r);
      final cfg = GrpcConfig.of(r)
        ..service = 'echo.Echo'
        ..method = 'Say';
      cfg.saveTo(r);
      expect(FlowConfig.of(r).steps, hasLength(1));
      expect(r.protocolConfig['service'], 'echo.Echo');
      cfg.service = '';
      cfg.saveTo(r);
      expect(r.protocolConfig.containsKey('service'), isFalse);
      expect(FlowConfig.of(r).steps, hasLength(1));
    });

    test('flows survive workspace export and import, and show in history '
        'diffs', () {
      final req = flowRequest(RequestKind.sse, 'https://x.test/events', [
        expectMsg(FlowMatch.any, event: 'ready', captures: {'id': 'id'}),
        FlowStep(kind: FlowStepKind.wait, ms: 10),
      ], timeoutMs: 9000);
      final col = CollectionModel(name: 'Realtime', requests: [req]);
      final json = buildWorkspaceJson([col], const []);
      // The app's import (file paths cleared) and the CLI's keep the flow.
      for (final keep in [false, true]) {
        final back = importApiFile(
          json,
          keepFilePaths: keep,
        ).collections.single.requests.single;
        final flow = FlowConfig.of(back);
        expect(flow.timeoutMs, 9000);
        expect(flow.steps.first.event, 'ready');
        expect(flow.steps.first.captures, {'id': 'id'});
        expect(flow.steps.last.ms, 10);
      }

      final edited = req.clone(sameId: true);
      FlowConfig.of(edited)
        ..steps.add(FlowStep(kind: FlowStepKind.close))
        ..saveTo(edited);
      final changes = diffRequests(req, edited);
      expect(changes.single.field, 'Protocol settings');
      expect(changes.single.after.join('\n'), contains('close'));
    });

    test('collection docs list a request\'s flow steps', () async {
      final req = flowRequest(RequestKind.websocket, 'wss://x.test/live', [
        send('{"op":"login","key":"sk_live_flow_secret"}'),
        expectMsg(FlowMatch.jsonEquals, path: 'type', value: 'ready'),
      ]);
      final col = CollectionModel(name: 'Live', requests: [req]);
      for (final doc in [
        buildCollectionMarkdown(col, secrets: {'sk_live_flow_secret'}),
        buildCollectionHtml(col, secrets: {'sk_live_flow_secret'}),
      ]) {
        expect(doc, contains('Flow (2 steps)'));
        expect(doc, contains('2. Expect JSON type ='));
        expect(doc, isNot(contains('sk_live_flow_secret')));
      }
      // The multi-page docs site uses the same blocks.
      final site = await buildDocsSite(
        col,
        secrets: {'sk_live_flow_secret'},
        languages: const [],
      );
      final pages = site.values.join('\n');
      expect(pages, contains('Flow (2 steps)'));
      expect(pages, isNot(contains('sk_live_flow_secret')));
    });

    test('bad values fall back to defaults', () {
      final c = FlowConfig.fromJson({
        'timeoutMs': -5,
        'steps': [
          {'type': 'nope', 'match': 'odd', 'timeoutMs': 'x'},
          'not a step',
        ],
      });
      expect(c.timeoutMs, 100);
      expect(c.steps.single.kind, FlowStepKind.expect);
      expect(c.steps.single.match, FlowMatch.any);
      expect(c.steps.single.timeoutMs, FlowStep.defaultStepTimeoutMs);
    });

    test('step labels never contain variable values', () {
      expect(flowStepLabel(send('{{token}}')), 'Send "{{token}}"');
      expect(
        flowStepLabel(expectMsg(FlowMatch.jsonEquals, path: 'a.b', value: '1')),
        'Expect JSON a.b = "1"',
      );
      expect(
        flowStepLabel(expectMsg(FlowMatch.any, event: 'tick')),
        'Expect event "tick" any message',
      );
    });
  });

  group('matching', () {
    FlowMessage got(String data, {String? event}) => FlowMessage(
      seq: 1,
      direction: FlowDirection.received,
      data: data,
      event: event,
    );
    bool hit(
      FlowStep s,
      String data, {
      String? event,
      Map<String, String>? v,
    }) =>
        PreparedExpect(s, v ?? const {}).check(got(data, event: event)).matched;

    test('each check type', () {
      expect(hit(expectMsg(FlowMatch.any), 'x'), isTrue);
      expect(hit(expectMsg(FlowMatch.contains, value: 'ell'), 'hello'), isTrue);
      expect(hit(expectMsg(FlowMatch.contains, value: 'z'), 'hello'), isFalse);
      expect(hit(expectMsg(FlowMatch.equals, value: 'hello'), 'hello'), isTrue);
      expect(
        hit(
          expectMsg(FlowMatch.equals, value: '{"b":2, "a":1}'),
          '{"a":1,"b":2}',
        ),
        isTrue,
        reason: 'JSON compares structurally',
      );
      expect(hit(expectMsg(FlowMatch.equals, value: 'hell'), 'hello'), isFalse);
      expect(
        hit(expectMsg(FlowMatch.regex, value: r'^tick \d+$'), 'tick 2'),
        isTrue,
      );
      expect(
        hit(expectMsg(FlowMatch.regex, value: r'^\d$'), 'tick 2'),
        isFalse,
      );
      const doc = '{"data":{"items":[{"id":7,"on":true,"tags":["a"]}]}}';
      FlowStep json(String path, String value) =>
          expectMsg(FlowMatch.jsonEquals, path: path, value: value);
      expect(hit(json('data.items[0].id', '7'), doc), isTrue);
      expect(hit(json('data.items[0].on', 'true'), doc), isTrue);
      expect(hit(json('data.items[0].tags', '["a"]'), doc), isTrue);
      expect(hit(json('data.items[0].id', '8'), doc), isFalse);
      expect(hit(json('data.items[0].id', '7'), 'not json'), isFalse);
      expect(
        hit(expectMsg(FlowMatch.jsonExists, path: 'data.items[0]'), doc),
        isTrue,
      );
      expect(
        hit(expectMsg(FlowMatch.jsonExists, path: 'data.items[1]'), doc),
        isFalse,
      );
    });

    test('variables, the SSE event name and sent messages', () {
      expect(
        hit(
          expectMsg(FlowMatch.equals, value: '{{want}}'),
          'yes',
          v: {'want': 'yes'},
        ),
        isTrue,
      );
      final tick = expectMsg(FlowMatch.any, event: 'tick');
      expect(hit(tick, '1', event: 'tick'), isTrue);
      expect(hit(tick, '1', event: 'message'), isFalse);
      final sent = FlowMessage(
        seq: 1,
        direction: FlowDirection.sent,
        data: 'x',
      );
      expect(
        PreparedExpect(expectMsg(FlowMatch.any), const {}).check(sent).matched,
        isFalse,
      );
    });

    test('an invalid regex or a missing path is a problem, not a miss', () {
      final bad = PreparedExpect(
        expectMsg(FlowMatch.regex, value: '(unclosed'),
        const {},
      );
      expect(bad.check(got('x')).problem, contains('not valid'));
      final noPath = PreparedExpect(expectMsg(FlowMatch.jsonExists), const {});
      expect(noPath.check(got('{}')).problem, contains('JSON path'));
    });

    test('a JSON schema check, reusing the Tests tab schema check', () {
      const schema =
          '{"type": "object", "required": ["type"], '
          '"properties": {"type": {"const": "ready"}}}';
      final step = expectMsg(FlowMatch.jsonSchema, value: schema);
      expect(hit(step, '{"type": "ready", "id": 1}'), isTrue);
      expect(hit(step, '{"type": "busy"}'), isFalse);
      expect(hit(step, '{"id": 1}'), isFalse);
      expect(hit(step, 'not json'), isFalse);
      expect(flowStepLabel(step), 'Expect message matching a JSON schema');
      final bad = PreparedExpect(
        expectMsg(FlowMatch.jsonSchema, value: '{"type": '),
        const {},
      );
      expect(
        bad.check(got('{}')).problem,
        contains('JSON schema is not valid'),
      );
    });

    test('grpc status names and numbers', () {
      expect(grpcStatusCode('OK'), 0);
      expect(grpcStatusCode('not_found'), 5);
      expect(grpcStatusCode('5'), 5);
      expect(grpcStatusCode('17'), isNull);
      expect(grpcStatusCode('WHATEVER'), isNull);
    });
  });

  group('WebSocket', () {
    test('send, expect, capture and use the capture later', () async {
      final scopes = VarScopes(
        environment: [KV(key: 'user', value: 'ada')],
      );
      final r = await run(
        flowRequest(RequestKind.websocket, ws.url, [
          expectMsg(
            FlowMatch.jsonEquals,
            path: 'type',
            value: 'welcome',
            captures: {'token': 'body.token'},
          ),
          send('{"op":"subscribe","token":"{{token}}"}', as: FlowPayload.json),
          expectMsg(FlowMatch.regex, value: r'^tick 1$'),
          expectMsg(FlowMatch.equals, value: 'tick 3'),
          send('echo:hi {{user}}'),
          expectMsg(FlowMatch.contains, value: 'hi ada'),
          FlowStep(kind: FlowStepKind.close),
        ]),
        scopes: scopes,
      );
      expect(
        r.pass,
        isTrue,
        reason: r.flow!.steps.map((s) => s.message).join('\n'),
      );
      expect(states(r), everyElement(FlowStepState.passed));
      expect(
        scopes.environment!.firstWhere((k) => k.key == 'token').effective,
        't-123',
      );
      expect(r.flow!.steps[0].message, contains('captured token'));
      expect(r.response.error, isNull);
      final sent = r.flow!.messages
          .where((m) => m.direction == FlowDirection.sent)
          .map((m) => m.data);
      expect(sent, contains('{"op":"subscribe","token":"t-123"}'));
    });

    test('expect sees messages that arrived before it began', () async {
      final r = await run(
        flowRequest(RequestKind.websocket, ws.url, [
          send('burst'),
          FlowStep(kind: FlowStepKind.wait, ms: 200),
          expectMsg(FlowMatch.equals, value: 'a'),
          expectMsg(FlowMatch.equals, value: 'b'),
          expectMsg(FlowMatch.equals, value: 'c'),
        ]),
      );
      expect(
        r.pass,
        isTrue,
        reason: r.flow!.steps.map((s) => s.message).join('\n'),
      );
    });

    test(
      'the cursor moves forward: an earlier message cannot match again',
      () async {
        final r = await run(
          flowRequest(RequestKind.websocket, ws.url, [
            send('burst'),
            expectMsg(FlowMatch.equals, value: 'b'),
            expectMsg(FlowMatch.equals, value: 'a', timeoutMs: 300),
            FlowStep(kind: FlowStepKind.close),
          ]),
        );
        expect(r.pass, isFalse);
        expect(states(r), [
          FlowStepState.passed,
          FlowStepState.passed,
          FlowStepState.failed,
          FlowStepState.notRun,
        ]);
        expect(
          r.flow!.steps[2].message,
          contains('No matching message within 300 ms'),
        );
        expect(r.flow!.steps[2].message, contains('"c"'));
        // A failed step is not a connection error.
        expect(r.response.error, isNull);
      },
    );

    test('a step timeout fails the step and stops the flow', () async {
      final clock = Stopwatch()..start();
      final r = await run(
        flowRequest(RequestKind.websocket, ws.url, [
          expectMsg(FlowMatch.contains, value: 'never', timeoutMs: 300),
          send('ping'),
        ]),
      );
      expect(clock.elapsedMilliseconds, lessThan(3000));
      expect(states(r), [FlowStepState.failed, FlowStepState.notRun]);
      expect(r.flow!.steps[0].message, contains('welcome'));
    });

    test('a closed connection fails a waiting expect at once', () async {
      final clock = Stopwatch()..start();
      final r = await run(
        flowRequest(RequestKind.websocket, ws.url, [
          send('bye'),
          expectMsg(FlowMatch.equals, value: 'never', timeoutMs: 8000),
        ]),
      );
      expect(clock.elapsedMilliseconds, lessThan(4000));
      expect(states(r), [FlowStepState.passed, FlowStepState.failed]);
      expect(
        r.flow!.steps[1].message,
        contains('The connection closed (code 1000) before a matching'),
      );
    });

    test('the flow time limit stops a long step', () async {
      final r = await run(
        flowRequest(RequestKind.websocket, ws.url, [
          FlowStep(kind: FlowStepKind.wait, ms: 5000),
          send('ping'),
        ], timeoutMs: 400),
      );
      expect(states(r), [FlowStepState.failed, FlowStepState.notRun]);
      expect(r.flow!.steps[0].message, contains('ran out of time'));
    });

    test('a refused connection is an error and nothing runs', () async {
      final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = free.port;
      await free.close();
      final r = await run(
        flowRequest(RequestKind.websocket, 'ws://127.0.0.1:$port/', [
          send('ping'),
        ]),
      );
      expect(r.pass, isFalse);
      expect(r.flow!.opened, isFalse);
      expect(r.response.error, contains('Could not connect'));
      expect(states(r), [FlowStepState.notRun]);
    });

    test('without steps it connects, records and passes', () async {
      final r = await run(
        flowRequest(RequestKind.websocket, ws.url, [], listenMs: 200),
      );
      expect(r.pass, isTrue);
      expect(r.flow!.steps, isEmpty);
      expect(r.flow!.messages.single.data, contains('welcome'));
      expect(r.flow!.summary, 'connected, 1 message received');
    });

    test('only ws and wss URLs are accepted', () async {
      final r = await run(
        flowRequest(RequestKind.websocket, 'ftp://127.0.0.1/', [send('x')]),
      );
      expect(r.pass, isFalse);
      expect(r.response.error, contains('WebSocket URLs start with'));
    });

    test('a JSON send is checked before it goes out', () async {
      final r = await run(
        flowRequest(RequestKind.websocket, ws.url, [
          send('{oops', as: FlowPayload.json),
        ]),
      );
      expect(states(r), [FlowStepState.failed]);
      expect(r.flow!.steps.single.message, contains('not valid JSON'));
    });

    test('cancelFlow stops a wait step at once', () async {
      final executor = RequestExecutor(http);
      final clock = Stopwatch()..start();
      final pending = run(
        flowRequest(RequestKind.websocket, ws.url, [
          FlowStep(kind: FlowStepKind.wait, ms: 30000),
        ]),
        executor: executor,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      executor.cancelFlow('flow-test', 'Stopped.');
      final r = await pending;
      expect(clock.elapsedMilliseconds, lessThan(5000));
      expect(r.response.error, 'Stopped.');
      expect(r.flow!.steps.single.message, 'Stopped.');
    });

    test('an invalid regular expression fails without waiting', () async {
      final clock = Stopwatch()..start();
      final r = await run(
        flowRequest(RequestKind.sse, '${sse.base}/open', [
          expectMsg(FlowMatch.regex, value: '(oops', timeoutMs: 8000),
        ]),
      );
      expect(clock.elapsedMilliseconds, lessThan(4000));
      expect(r.flow!.steps.single.message, contains('is not valid'));
    });

    test('cancelFlow stops a running flow', () async {
      final executor = RequestExecutor(http);
      final clock = Stopwatch()..start();
      final pending = run(
        flowRequest(RequestKind.websocket, ws.url, [
          expectMsg(FlowMatch.contains, value: 'never', timeoutMs: 20000),
        ]),
        executor: executor,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      executor.cancelFlow('flow-test');
      final r = await pending;
      expect(clock.elapsedMilliseconds, lessThan(5000));
      expect(r.pass, isFalse);
      expect(r.response.error, 'Cancelled.');
    });
  });

  group('Server-Sent Events', () {
    test('event names, JSON and the end of the stream', () async {
      final r = await run(
        flowRequest(RequestKind.sse, '${sse.base}/events', [
          expectMsg(
            FlowMatch.jsonEquals,
            event: 'greeting',
            path: 'hello',
            value: 'world',
            captures: {'n': 'n'},
          ),
          expectMsg(FlowMatch.any, event: 'tick'),
        ]),
      );
      expect(
        r.pass,
        isTrue,
        reason: r.flow!.steps.map((s) => s.message).join('\n'),
      );
      final events = r.flow!.messages.map((m) => m.event).toList();
      expect(events, ['greeting', 'message', 'tick']);
    });

    test('an ended stream fails a waiting expect at once', () async {
      final clock = Stopwatch()..start();
      final r = await run(
        flowRequest(RequestKind.sse, '${sse.base}/events', [
          expectMsg(FlowMatch.any, event: 'never', timeoutMs: 8000),
        ]),
      );
      expect(clock.elapsedMilliseconds, lessThan(4000));
      expect(r.flow!.steps.single.message, contains('The stream ended'));
    });

    test('SSE cannot send, and a 404 is a connection error', () async {
      final sendStep = await run(
        flowRequest(RequestKind.sse, '${sse.base}/open', [send('x')]),
      );
      expect(sendStep.flow!.steps.single.message, contains('cannot use'));
      final missing = await run(
        flowRequest(RequestKind.sse, '${sse.base}/missing', []),
      );
      expect(missing.pass, isFalse);
      expect(missing.response.error, contains('404'));
    });

    test('close stops the stream; a reconnect never happens', () async {
      final before = sse.requests.length;
      final r = await run(
        flowRequest(
          RequestKind.sse,
          '${sse.base}/events',
          [
            expectMsg(FlowMatch.any, event: 'tick'),
            FlowStep(kind: FlowStepKind.wait, ms: 300),
          ],
          protocol: {'autoReconnect': true, 'defaultRetryMs': 50},
        ),
      );
      expect(r.pass, isTrue);
      expect(sse.requests.length - before, 1);
    });
  });

  group('gRPC', () {
    RequestModel call(
      String method,
      List<FlowStep> steps, {
      String message = '{}',
    }) {
      final r = flowRequest(RequestKind.grpc, '127.0.0.1:${grpc.port}', steps);
      final cfg = GrpcConfig.of(r)
        ..source = GrpcSchemaSource.protoFiles
        ..protoText = echoProto
        ..service = 'echo.Echo'
        ..method = method
        ..message = message
        ..emitDefaults = false;
      cfg.saveTo(r);
      return r;
    }

    test('unary: send, expect and the implicit OK status', () async {
      final r = await run(
        call('Say', [
          send('{"text":"{{name}}"}'),
          expectMsg(FlowMatch.jsonEquals, path: 'text', value: 'hello Ada'),
        ]),
        scopes: VarScopes(session: {'name': 'Ada'}),
      );
      expect(
        r.pass,
        isTrue,
        reason: r.flow!.steps.map((s) => s.message).join('\n'),
      );
      expect(r.flow!.steps.last.implicit, isTrue);
      expect(r.flow!.steps.last.label, 'Status is OK (end of call)');
      expect(r.flow!.status!.ok, isTrue);
    });

    test('server streaming', () async {
      final r = await run(
        call('Repeat', [
          send('{"text":"x","times":3}'),
          expectMsg(FlowMatch.jsonEquals, path: 'index', value: '1'),
          expectMsg(FlowMatch.jsonEquals, path: 'index', value: '2'),
          FlowStep(kind: FlowStepKind.expectStatus, status: 'OK'),
        ]),
      );
      expect(
        r.pass,
        isTrue,
        reason: r.flow!.steps.map((s) => s.message).join('\n'),
      );
      expect(r.flow!.steps.where((s) => s.implicit), isEmpty);
    });

    test('client streaming: close half-closes, then the reply comes', () async {
      final r = await run(
        call('Collect', [
          send('{"text":"a"}'),
          send('{"text":"b"}'),
          FlowStep(kind: FlowStepKind.close),
          expectMsg(FlowMatch.jsonEquals, path: 'text', value: 'a+b'),
          FlowStep(kind: FlowStepKind.expectStatus),
        ]),
      );
      expect(
        r.pass,
        isTrue,
        reason: r.flow!.steps.map((s) => s.message).join('\n'),
      );
    });

    test('bidirectional streaming answers each message', () async {
      final r = await run(
        call('Chat', [
          send('{"text":"one"}'),
          expectMsg(FlowMatch.jsonEquals, path: 'text', value: 're: one'),
          send('{"text":"two"}'),
          expectMsg(FlowMatch.contains, value: 're: two'),
          FlowStep(kind: FlowStepKind.expectStatus, status: '0'),
        ]),
      );
      expect(
        r.pass,
        isTrue,
        reason: r.flow!.steps.map((s) => s.message).join('\n'),
      );
    });

    test('an expected error status passes; an unexpected one fails', () async {
      final expected = await run(
        call('Fail', [
          FlowStep(kind: FlowStepKind.expectStatus, status: 'NOT_FOUND'),
        ]),
      );
      expect(expected.pass, isTrue);
      expect(expected.flow!.status!.code, 5);

      final implicit = await run(call('Fail', []));
      expect(implicit.pass, isFalse);
      expect(implicit.flow!.steps.single.implicit, isTrue);
      expect(implicit.flow!.steps.single.message, contains('NOT_FOUND'));

      final wrong = await run(
        call('Say', [
          FlowStep(kind: FlowStepKind.expectStatus, status: 'NOT_FOUND'),
        ]),
      );
      expect(wrong.pass, isFalse);
      expect(wrong.flow!.steps.single.message, contains('Expected NOT_FOUND'));
    });

    test('without send steps the saved message is sent', () async {
      final r = await run(call('Say', [], message: '{"text":"saved"}'));
      expect(r.pass, isTrue);
      expect(r.flow!.messages.last.data, contains('hello saved'));
    });

    test(
      'a unary call takes one message; bad messages fail the step',
      () async {
        final twice = await run(
          call('Say', [send('{"text":"a"}'), send('{"text":"b"}')]),
        );
        expect(twice.flow!.steps[1].message, contains('takes one request'));
        final bad = await run(call('Say', [send('{"nope":1}')]));
        expect(bad.flow!.steps.single.message, contains('does not fit'));
      },
    );

    test('unknown methods and addresses are connection errors', () async {
      final missing = await run(call('Nope', []));
      expect(missing.response.error, contains('echo.Echo/Nope'));
      final r = call('Say', [])..url = 'grpc://';
      final address = await run(r);
      expect(address.response.error, contains('Invalid server address'));
    });
  });

  group('scripts', () {
    late ScriptEngine engine;
    setUpAll(() => engine = createScriptEngine()!);
    tearDownAll(() => engine.dispose());

    RequestModel scripted() =>
        flowRequest(RequestKind.websocket, ws.url, [
            send('echo:{{greeting}}'),
            expectMsg(FlowMatch.equals, value: 'hello', timeoutMs: 500),
          ])
          ..preRequestScript = "pm.variables.set('greeting', 'hello');"
          ..testScript = '''
pm.test('saw the echo', () => {
  const got = pm.messages.filter((m) => m.direction === 'received');
  pm.expect(got.map((m) => m.data)).to.include('hello');
});
pm.test('welcome first', () => {
  // The send may go out before the welcome arrives: look at what came in.
  const first = pm.messages.find((m) => m.direction === 'received');
  pm.expect(first.json().type).to.equal('welcome');
});
''';

    test(
      'pre-request scripts set variables; test scripts read pm.messages',
      () async {
        final r = await run(
          scripted(),
          executor: RequestExecutor(http, engine: engine),
        );
        expect(
          r.pass,
          isTrue,
          reason:
              '${r.scriptError} ${r.flow!.steps.map((s) => s.message)} '
              '${r.scriptTests.map((t) => '${t.name}: ${t.error}')}',
        );
        expect(r.scriptTests.map((t) => t.pass), [true, true]);
      },
    );

    test('a failing script test fails the flow', () async {
      final req = scripted()
        ..testScript = "pm.test('no', () => pm.expect(1).to.equal(2));";
      final r = await run(req, executor: RequestExecutor(http, engine: engine));
      expect(r.flow!.pass, isTrue);
      expect(r.pass, isFalse);
    });

    test('scripts of an untrusted collection do not run', () async {
      final col = CollectionModel(name: 'Imported')..untrusted = true;
      final req = scripted();
      final r = await RequestExecutor(http, engine: engine).execute(
        req,
        ExecContext(scopes: VarScopes(), collection: col, record: false),
      );
      expect(r.scriptTests, isEmpty);
      expect(r.logs.single.message, contains('Scripts were not run'));
      // Without its pre-request script the variable is empty.
      expect(r.flow!.steps[1].state, FlowStepState.failed);

      final own = scripted()..untrustedScripts = true;
      final r2 = await RequestExecutor(
        http,
        engine: engine,
      ).execute(own, ExecContext(scopes: VarScopes(), record: false));
      expect(r2.scriptTests, isEmpty);
      expect(r2.logs.single.message, contains('have not been allowed'));
    });

    test('collection and folder scripts do not run for flows', () async {
      // A collection-level HTTP test would fail every streaming request;
      // only the request's own scripts run, as in Postman.
      final col = CollectionModel(
        name: 'Shop',
        testScript:
            "pm.test('status 200', () => pm.response.to.have.status(200));",
        preRequestScript: "pm.variables.set('greeting', 'from collection');",
        folders: {
          'Live': FolderMeta(
            preRequestScript: "pm.variables.set('greeting', 'from folder');",
            testScript: "pm.test('folder test', () => {});",
          ),
        },
      );
      final req = scripted()..folder = 'Live';
      final r = await RequestExecutor(http, engine: engine).execute(
        req,
        ExecContext(scopes: VarScopes(), collection: col, record: false),
      );
      expect(r.pass, isTrue, reason: '${r.scriptTests.map((t) => t.name)}');
      expect(r.scriptTests.map((t) => t.name), [
        'saw the echo',
        'welcome first',
      ]);
      // The request's own pre-request script set the value it sent.
      expect(ws.received, contains('echo:hello'));

      final chain = scriptChain(req, col, ScriptPhase.test);
      expect(chain.map((s) => s.origin), ['Request ${req.name}']);
      final httpChain = scriptChain(
        RequestModel(name: 'H', folder: 'Live'),
        col,
        ScriptPhase.test,
      );
      expect(httpChain.map((s) => s.origin), [
        'Collection Shop',
        'Folder Live',
      ]);
    });

    test('consent is only asked for a flow\'s own scripts', () {
      final col = CollectionModel(
        name: 'Imported',
        testScript: "pm.test('t', () => {});",
      )..untrusted = true;
      final bare = flowRequest(RequestKind.websocket, ws.url, []);
      expect(needsScriptConsent(col, [bare]), isFalse);
      expect(needsScriptConsent(col, [RequestModel(url: 'http://x')]), isTrue);
      expect(needsScriptConsent(col, [scripted()]), isTrue);
    });

    test('no test script runs when the connection failed', () async {
      final req = flowRequest(RequestKind.sse, '${sse.base}/missing', [])
        ..testScript = "pm.test('t', () => {});";
      final r = await run(req, executor: RequestExecutor(http, engine: engine));
      expect(r.scriptTests, isEmpty);
      expect(r.pass, isFalse);
    });
  });

  group('app runner', () {
    test(
      'runs flows, keeps step results without transcripts, lists skips',
      () async {
        final runner = RunnerService(http);
        addTearDown(runner.dispose);
        await runner.start(
          requests: [
            flowRequest(RequestKind.websocket, ws.url, [
              send('ping'),
              expectMsg(FlowMatch.equals, value: 'pong'),
            ]),
            RequestModel(name: 'Chat', kind: RequestKind.socketio, url: 'x'),
            flowRequest(RequestKind.websocket, ws.url, [
              send('ping'),
              expectMsg(FlowMatch.equals, value: 'PONG', timeoutMs: 200),
            ]),
          ],
        );
        expect(runner.total, 3);
        expect(runner.passed, 2);
        final ok = runner.results[0];
        expect(ok.pass, isTrue);
        expect(ok.flow!.steps, hasLength(2));
        expect(ok.flow!.transcript, isEmpty, reason: 'the runner keeps checks');
        final skipped = runner.results[1];
        expect(skipped.skipped, isTrue);
        expect(skipped.skipReason, contains('Socket.IO'));
        expect(runner.results[2].pass, isFalse);
        // Flows stay out of the response times.
        expect(runner.avgMs, 0);
      },
    );

    test('Stop cancels a running flow', () async {
      final runner = RunnerService(http);
      addTearDown(runner.dispose);
      final clock = Stopwatch()..start();
      final run = runner.start(
        requests: [
          flowRequest(RequestKind.websocket, ws.url, [
            expectMsg(FlowMatch.contains, value: 'never', timeoutMs: 20000),
          ]),
        ],
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      runner.stop();
      await run;
      expect(clock.elapsedMilliseconds, lessThan(5000));
    });
  });

  group('other kinds', () {
    test('Socket.IO and MQTT are skipped with a reason', () async {
      for (final kind in [RequestKind.socketio, RequestKind.mqtt]) {
        final r = await run(RequestModel(kind: kind, url: 'http://x'));
        expect(r.skipped, isTrue);
        expect(r.pass, isTrue);
        expect(r.skipReason, contains('${kind.label} requests are not run'));
      }
    });
  });
}
