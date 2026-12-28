import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/cli/cli.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/flows/flow_model.dart';
import 'package:api_workbench/services/grpc/grpc.dart';
import 'package:api_workbench/services/scripting/engine_factory.dart';
import 'package:api_workbench/services/scripting/script_engine.dart';
import 'package:api_workbench/services/workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart' show Server;

import 'support/flow_servers.dart';
import 'support/grpc_echo.dart';

/// `apiworkbench-cli run` with WebSocket, SSE and gRPC flows against local
/// servers: every reporter shows the steps, transcripts are masked and
/// cut, and the run options apply to flows.
void main() {
  late FlowWsServer ws;
  late FlowSseServer sse;
  late Server grpc;
  late Directory dir;
  const secret = 'sup3r-s3cret-key';

  setUpAll(() async {
    ws = await FlowWsServer.start();
    sse = await FlowSseServer.start();
    grpc = Server.create(
      services: [
        EchoService(buildPool({'echo.proto': echoProto})),
      ],
    );
    await grpc.serve(address: InternetAddress.loopbackIPv4, port: 0);
  });

  tearDownAll(() async {
    await ws.close();
    await sse.close();
    await grpc.shutdown();
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aw_cli_flows_');
  });
  tearDown(() => dir.delete(recursive: true));

  String file(String name, String text) {
    final f = File('${dir.path}/$name')..writeAsStringSync(text);
    return f.path;
  }

  Future<({int code, String out, String err})> cli(
    List<String> args, {
    ScriptEngine? Function()? engine,
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      [...args, '--working-dir', dir.path],
      out: out,
      err: err,
      engineFactory: engine ?? () => null,
      // Unicode glyphs on every platform (Windows Terminal sets this), so
      // the expectations below hold on Windows too.
      env: const {'WT_SESSION': 'test'},
      isTerminal: false,
    );
    return (code: code, out: '$out', err: '$err');
  }

  RequestModel flow(
    String name,
    RequestKind kind,
    String url,
    List<FlowStep> steps, {
    int? timeoutMs,
    String folder = '',
  }) {
    final r = RequestModel(name: name, kind: kind, url: url, folder: folder);
    FlowConfig(
      steps: steps,
      timeoutMs: timeoutMs ?? FlowConfig.defaultTimeoutMs,
      listenMs: 100,
    ).saveTo(r);
    return r;
  }

  FlowStep send(String text) => FlowStep(kind: FlowStepKind.send, text: text);
  FlowStep expectMsg(
    FlowMatch m, {
    String value = '',
    String path = '',
    String event = '',
    int timeoutMs = 3000,
    Map<String, String>? captures,
  }) => FlowStep(
    kind: FlowStepKind.expect,
    match: m,
    value: value,
    path: path,
    event: event,
    timeoutMs: timeoutMs,
    captures: captures,
  );

  RequestModel grpcSay() {
    final r = flow('Say hello', RequestKind.grpc, '127.0.0.1:${grpc.port}', [
      send('{"text":"{{name}}"}'),
      expectMsg(FlowMatch.jsonEquals, path: 'text', value: 'hello Ada'),
    ]);
    (GrpcConfig.of(r)
          ..source = GrpcSchemaSource.protoFiles
          ..protoText = echoProto
          ..service = 'echo.Echo'
          ..method = 'Say')
        .saveTo(r);
    return r;
  }

  CollectionModel realtime() => CollectionModel(
    name: 'Realtime',
    requests: [
      flow('Ticker', RequestKind.websocket, '{{wsUrl}}', [
          expectMsg(
            FlowMatch.jsonEquals,
            path: 'type',
            value: 'welcome',
            captures: {'token': 'token'},
          ),
          send('{"op":"subscribe","token":"{{token}}"}'),
          expectMsg(FlowMatch.equals, value: 'tick 3'),
          send('echo:key={{apiKey}}'),
          expectMsg(FlowMatch.contains, value: 'key='),
          FlowStep(kind: FlowStepKind.close),
        ], folder: 'Streams')
        ..testScript = '''
pm.test('three ticks', () => {
  const ticks = pm.messages.filter((m) => m.data.startsWith('tick'));
  pm.expect(ticks).to.have.lengthOf(3);
});''',
      flow('Events', RequestKind.sse, '${sse.base}/events', [
        expectMsg(FlowMatch.jsonExists, event: 'greeting', path: 'hello'),
      ], folder: 'Streams'),
      RequestModel(name: 'Chat', kind: RequestKind.socketio, url: 'http://x'),
      grpcSay(),
    ],
  );

  EnvironmentModel env() => EnvironmentModel(
    name: 'Local',
    variables: [
      KV(key: 'wsUrl', value: ws.url),
      KV(key: 'name', value: 'Ada'),
      KV(key: 'apiKey', value: secret, secret: true),
    ],
  );

  // Exported with its secrets: the flows below need the secret variable.
  String workspace(List<CollectionModel> cols, [List<EnvironmentModel>? e]) =>
      file(
        'workspace.json',
        buildWorkspaceJson(cols, e ?? [env()], includeSecrets: true),
      );

  test('flows run; every reporter shows the steps, masked', () async {
    final path = workspace([realtime()]);
    final json = '${dir.path}/r.json';
    final junit = '${dir.path}/r.xml';
    final html = '${dir.path}/r.html';
    final r = await cli([
      'run',
      path,
      '-e',
      'Local',
      '-r',
      'cli,json,junit,html',
      '--reporter-json-export',
      json,
      '--reporter-junit-export',
      junit,
      '--reporter-html-export',
      html,
      '--verbose',
    ], engine: createScriptEngine);
    expect(r.code, 0, reason: '${r.out}\n${r.err}');

    // The secret went over the wire, but no report shows it, nor the
    // cookie the gRPC server set in its response headers.
    expect(ws.received, contains('echo:key=$secret'));
    for (final text in [
      r.out,
      File(json).readAsStringSync(),
      File(junit).readAsStringSync(),
      File(html).readAsStringSync(),
    ]) {
      expect(text, isNot(contains(secret)));
      expect(text, isNot(contains('s3ss10n-cookie')));
    }
    expect(File(json).readAsStringSync(), contains('set-cookie: sid='));

    // cli: a line per step, the transcript with --verbose, the skip reason.
    expect(r.out, contains('WS ${ws.url}'));
    expect(r.out, contains('✓ Step 1: Expect JSON type = "welcome"'));
    expect(r.out, contains('✓ Step 6: Close'));
    expect(r.out, contains('✓ three ticks'));
    expect(r.out, contains('↓ tick 2'));
    expect(r.out, contains('skipped: Socket.IO requests are not run'));
    expect(r.out, contains('flow steps'));
    expect(r.out, contains('✓ Status is OK (end of call)'));

    final report = jsonDecode(File(json).readAsStringSync()) as Map;
    final summary = report['summary'] as Map;
    // 6 + 1 + 3 (two steps and the implicit gRPC status).
    expect(summary['flowSteps'], containsPair('total', 10));
    expect(summary['flowSteps'], containsPair('failed', 0));
    final runs = (report['executions'] as List).cast<Map>();
    final ticker = runs.firstWhere((e) => e['name'] == 'Ticker');
    final f = ticker['flow'] as Map;
    expect(f['kind'], 'websocket');
    expect((f['steps'] as List).first, containsPair('state', 'passed'));
    final lines = (f['transcript'] as List).cast<Map>();
    expect(
      lines.where((l) => l['direction'] == 'sent').map((l) => l['text']),
      contains(contains('key=')),
    );
    final chat = runs.firstWhere((e) => e['name'] == 'Chat');
    expect(chat['skipped'], isTrue);
    expect(chat['skipReason'], contains('Socket.IO requests are not run'));
    final say = runs.firstWhere((e) => e['name'] == 'Say hello');
    expect((say['flow'] as Map)['status'], '0 OK');

    final xml = File(junit).readAsStringSync();
    expect(
      xml,
      contains(
        'classname="Realtime.Streams" name="Step 1: Expect JSON type = '
        '&quot;welcome&quot;"',
      ),
    );
    expect(xml, contains('name="Step 6: Close"'));
    expect(xml, contains('name="Status is OK (end of call)"'));
    expect(xml, contains('<skipped message="Socket.IO requests are not run'));
    expect(xml, contains('<system-out>'));
    // The JUnit schema orders a suite's test cases before its system-out.
    final tickerSuite = xml.substring(
      xml.indexOf('<testsuite name="Ticker"'),
      xml.indexOf('</testsuite>', xml.indexOf('<testsuite name="Ticker"')),
    );
    expect(
      tickerSuite.indexOf('<system-out>'),
      greaterThan(tickerSuite.lastIndexOf('<testcase')),
    );
    expect(xml, contains('RECEIVED [greeting]'));
    expect(xml, isNot(contains('<failure')));

    final page = File(html).readAsStringSync();
    expect(page, contains('Transcript ('));
    expect(page, contains('pass Step 2: Send'));
  });

  test('collection scripts written for HTTP leave flows alone', () async {
    final col = CollectionModel(
      name: 'Shared tests',
      testScript:
          "pm.test('status is 200', () => pm.response.to.have.status(200));",
      requests: [
        flow('Ticker', RequestKind.websocket, ws.url, [
          FlowStep(kind: FlowStepKind.send, text: 'ping'),
          expectMsg(FlowMatch.equals, value: 'pong'),
        ]),
      ],
    );
    final r = await cli([
      'run',
      workspace([col]),
    ], engine: createScriptEngine);
    expect(r.code, 0, reason: r.out);
    expect(r.out, isNot(contains('status is 200')));
    expect(r.out, contains('✓ Step 2: Expect message equal to "pong"'));
  });

  test('a failed step fails the run; --bail stops there', () async {
    final col = CollectionModel(
      name: 'Bad',
      requests: [
        flow('Wrong', RequestKind.websocket, ws.url, [
          send('ping'),
          expectMsg(FlowMatch.equals, value: 'PONG', timeoutMs: 300),
          FlowStep(kind: FlowStepKind.close),
        ]),
        flow('Next', RequestKind.websocket, ws.url, []),
      ],
    );
    final path = workspace([col]);
    final json = '${dir.path}/bad.json';
    final summary = '${dir.path}/summary.md';
    final r = await cli([
      'run',
      path,
      '--bail',
      '--reporter-json-export',
      json,
      '--reporter-summary-export',
      summary,
    ]);
    expect(r.code, 1);
    final md = File(summary).readAsStringSync();
    expect(md, contains('| Flow steps | 2 | 1 |'));
    expect(md, contains('| StepError |'));
    final report = jsonDecode(File(json).readAsStringSync()) as Map;
    expect(report['stoppedEarly'], isTrue);
    expect(report['executions'], hasLength(1));
    final failure = (report['failures'] as List).single as Map;
    expect(failure['type'], 'StepError');
    expect(failure['message'], 'Step 2: Expect message equal to "PONG"');
    expect(failure['detail'], contains('"pong"'));
    final steps =
        ((report['executions'] as List).single as Map)['flow']['steps'] as List;
    expect(steps.map((s) => (s as Map)['state']), [
      'passed',
      'failed',
      'notRun',
    ]);
    expect(r.out, contains('– Step 3: Close (not run)'));
  });

  test('--timeout-request limits the whole flow', () async {
    final col = CollectionModel(
      name: 'Slow',
      requests: [
        flow('Waits', RequestKind.websocket, ws.url, [
          expectMsg(FlowMatch.contains, value: 'never', timeoutMs: 20000),
        ]),
      ],
    );
    final clock = Stopwatch()..start();
    final r = await cli([
      'run',
      workspace([col]),
      '--timeout-request',
      '400',
    ]);
    expect(clock.elapsedMilliseconds, lessThan(8000));
    expect(r.code, 1);
    expect(r.out, contains('The request timed out after 400 ms.'));
  });

  test('data rows, iterations and --delay-request', () async {
    final col = CollectionModel(
      name: 'Rows',
      requests: [
        flow('Echo row', RequestKind.websocket, ws.url, [
          send('echo:row {{id}}'),
          expectMsg(FlowMatch.equals, value: 'row {{id}}'),
        ]),
      ],
    );
    final before = ws.received.length;
    final clock = Stopwatch()..start();
    final r = await cli([
      'run',
      workspace([col]),
      '-d',
      file('rows.csv', 'id\n7\n8\n'),
      '--delay-request',
      '300',
    ]);
    expect(r.code, 0, reason: r.out);
    expect(ws.received.sublist(before), ['echo:row 7', 'echo:row 8']);
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(600));
    expect(r.out, contains('Iteration 2/2'));
  });

  test('transcripts are cut per message and per request', () async {
    final col = CollectionModel(
      name: 'Big',
      requests: [
        flow('Many', RequestKind.websocket, ws.url, [
          send('long:5000'),
          expectMsg(FlowMatch.regex, value: r'^x+$'),
          send('many:250'),
          expectMsg(FlowMatch.equals, value: 'item 250'),
        ]),
      ],
    );
    final json = '${dir.path}/big.json';
    final r = await cli([
      'run',
      workspace([col]),
      '--reporter-json-export',
      json,
    ]);
    expect(r.code, 0, reason: r.out);
    final f =
        ((jsonDecode(File(json).readAsStringSync()) as Map)['executions']
                    as List)
                .single['flow']
            as Map;
    final lines = (f['transcript'] as List).cast<Map>();
    expect(lines, hasLength(200));
    expect(f['transcriptOmitted'], greaterThan(50));
    final long = lines.firstWhere(
      (l) => (l['text'] as String).startsWith('xxx'),
    );
    expect((long['text'] as String).length, lessThan(2010));
    expect(long['size'], 5000);
  });

  test('a request whose settings cannot be read fails alone', () async {
    final broken = flow(
      'Broken',
      RequestKind.grpc,
      '127.0.0.1:${grpc.port}',
      [],
    )..protocolConfig['tls'] = 'yes';
    final col = CollectionModel(
      name: 'Mixed',
      requests: [
        broken,
        flow('Next', RequestKind.websocket, ws.url, [
          FlowStep(kind: FlowStepKind.send, text: 'echo:after the broken one'),
          expectMsg(FlowMatch.equals, value: 'after the broken one'),
        ]),
      ],
    );
    final json = '${dir.path}/broken.json';
    final r = await cli([
      'run',
      workspace([col]),
      '--reporter-json-export',
      json,
    ]);
    expect(r.code, 1, reason: r.out);
    expect(r.out, contains('The saved gRPC settings cannot be read'));
    expect(ws.received, contains('echo:after the broken one'));
    final runs =
        (jsonDecode(File(json).readAsStringSync()) as Map)['executions']
            as List;
    expect(runs.map((e) => (e as Map)['passed']), [false, true]);
  });

  test('credentials in a WebSocket URL are masked in transcripts', () async {
    final col = CollectionModel(
      name: 'Token in URL',
      requests: [
        flow(
          'Ticker',
          RequestKind.websocket,
          '${ws.url}?access_token=plain-tok-123',
          [],
        ),
      ],
    );
    final json = '${dir.path}/url.json';
    final r = await cli([
      'run',
      workspace([col]),
      '--verbose',
      '--reporter-json-export',
      json,
    ]);
    expect(r.code, 0, reason: r.out);
    expect(r.out, contains('Connecting to ws://127.0.0.1'));
    for (final text in [r.out, File(json).readAsStringSync()]) {
      expect(text, isNot(contains('plain-tok-123')));
    }
  });

  test('.proto files outside the working directory are refused', () async {
    final outside = await Directory.systemTemp.createTemp('aw_proto_');
    addTearDown(() => outside.delete(recursive: true));
    final proto = File('${outside.path}/echo.proto')
      ..writeAsStringSync(echoProto);
    final r0 = flow('Say', RequestKind.grpc, '127.0.0.1:${grpc.port}', []);
    (GrpcConfig.of(r0)
          ..source = GrpcSchemaSource.protoFiles
          ..protoPaths = [proto.path]
          ..service = 'echo.Echo'
          ..method = 'Say')
        .saveTo(r0);
    final path = workspace([
      CollectionModel(name: 'Proto', requests: [r0]),
    ]);
    final r = await cli(['run', path]);
    expect(r.code, 1);
    expect(r.out, contains('outside the working directory'));

    // Inside it, the same file is read.
    File('${dir.path}/echo.proto').writeAsStringSync(echoProto);
    (GrpcConfig.of(r0)..protoPaths = ['echo.proto']).saveTo(r0);
    final inside = await cli([
      'run',
      workspace([
        CollectionModel(name: 'Proto', requests: [r0]),
      ]),
    ]);
    expect(inside.code, 0, reason: inside.out);
  });
}
