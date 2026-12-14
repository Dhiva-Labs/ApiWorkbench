import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/scripting/engine_factory.dart';
import 'package:api_workbench/services/scripting/script_engine.dart';
import 'package:api_workbench/services/var_scopes.dart';
import 'package:flutter_test/flutter_test.dart';

/// `pm.messages` and the `pm.response` guard of WebSocket, SSE and gRPC
/// requests, with the real script engine.
void main() {
  late ScriptEngine engine;

  setUpAll(() => engine = createScriptEngine()!);
  tearDownAll(() => engine.dispose());

  final at = DateTime.utc(2026, 12, 15, 10);
  final messages = [
    {
      'direction': 'sent',
      'data': '{"op":"login"}',
      'binary': false,
      'time': at.millisecondsSinceEpoch,
    },
    {
      'direction': 'received',
      'data': '{"type":"welcome","token":"t-1"}',
      'event': 'greeting',
      'binary': false,
      'time': at.millisecondsSinceEpoch + 5,
    },
  ];

  Future<ScriptOutcome> runScript(
    String code, {
    ScriptPhase phase = ScriptPhase.test,
    String? protocol = 'WebSocket',
    List<Map<String, Object?>>? msgs,
  }) => engine.run(
    [ScriptSource(code, 'Request')],
    ScriptContext(
      phase: phase,
      request: RequestModel(kind: RequestKind.websocket, url: 'ws://x'),
      scopes: VarScopes(),
      info: const ScriptInfo(requestName: 'WS', requestId: '1'),
      protocol: protocol,
      messages: msgs ?? (phase == ScriptPhase.test ? messages : null),
    ),
  );

  test('pm.messages lists what was sent and received', () async {
    final out = await runScript('''
pm.test('two messages', () => pm.expect(pm.messages).to.have.lengthOf(2));
pm.test('directions', () => {
  pm.expect(pm.messages.map((m) => m.direction)).to.eql(['sent', 'received']);
});
pm.test('json()', () => pm.expect(pm.messages[1].json().token).to.equal('t-1'));
pm.test('event and time', () => {
  pm.expect(pm.messages[1].event).to.equal('greeting');
  pm.expect(pm.messages[0].event).to.equal(undefined);
  pm.expect(pm.messages[1].time).to.be.a('date');
  pm.expect(pm.messages[1].time - pm.messages[0].time).to.equal(5);
});
pm.collectionVariables.set('token', pm.messages[1].json().token);
''');
    expect(out.error, isNull);
    expect([
      for (final t in out.tests) '${t.name}: ${t.pass} ${t.error ?? ''}',
    ], everyElement(contains(': true')));
    expect(out.tests, hasLength(4));
  });

  test('json() on text says what is wrong', () async {
    final out = await runScript(
      "pm.test('j', () => pm.messages[0].json());",
      msgs: [
        {'direction': 'received', 'data': 'plain', 'time': 0},
      ],
    );
    expect(out.tests.single.pass, isFalse);
    expect(out.tests.single.error, contains('not valid JSON'));
  });

  test('pm.response is a clear error, inside a test or not', () async {
    final inTest = await runScript(
      "pm.test('status', () => pm.response.to.have.status(200));",
    );
    expect(inTest.error, isNull);
    expect(inTest.tests.single.pass, isFalse);
    expect(
      inTest.tests.single.error,
      contains(
        'pm.response is not available for WebSocket requests: read '
        'pm.messages instead',
      ),
    );

    final bare = await runScript('const code = pm.response.code;');
    expect(bare.error, contains('pm.response is not available'));
  });

  test('shared scripts can tell streaming requests apart', () async {
    final out = await runScript('''
pm.test('guard', () => {
  if (pm.messages) pm.expect(pm.messages.length).to.be.above(0);
  else pm.response.to.have.status(200);
});
''');
    expect(out.tests.single.pass, isTrue);
  });

  test(
    'pre-request scripts have no pm.messages; HTTP keeps pm.response',
    () async {
      final pre = await runScript(
        "pm.variables.set('has', String(pm.messages === undefined));",
        phase: ScriptPhase.preRequest,
      );
      expect(pre.error, isNull);

      final http = await engine.run(
        [
          const ScriptSource(
            "pm.test('r', () => pm.expect(pm.response.code).to.equal(201));"
                "pm.test('m', () => pm.expect(pm.messages).to.equal(undefined));",
            'Request',
          ),
        ],
        ScriptContext(
          phase: ScriptPhase.test,
          request: RequestModel(url: 'http://x'),
          response: ResponseData(statusCode: 201),
          scopes: VarScopes(),
          info: const ScriptInfo(requestName: 'H', requestId: '2'),
        ),
      );
      expect(http.tests.map((t) => t.pass), [true, true]);
    },
  );
}
