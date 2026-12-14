import 'dart:convert';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/assertions.dart';
import 'package:api_workbench/services/collection_docs.dart';
import 'package:api_workbench/services/executor.dart';
import 'package:api_workbench/services/postman_export.dart';
import 'package:api_workbench/services/runner.dart';
import 'package:api_workbench/services/scripting/engine_factory.dart';
import 'package:api_workbench/services/scripting/script_engine.dart';
import 'package:api_workbench/services/var_scopes.dart';
import 'package:flutter_test/flutter_test.dart';

ResponseData _resp({
  int status = 200,
  String body = '',
  Map<String, List<String>> headers = const {},
  List<int>? bytes,
}) => ResponseData(
  statusCode: status,
  headers: headers,
  bodyBytes: bytes ?? utf8.encode(body),
  durationMs: 10,
);

AssertionResult _one(
  AssertKind kind,
  ResponseData res, {
  String target = '',
  String expected = '',
}) => evaluateAssertions(
  RequestModel(
    url: 'https://x',
    assertions: [
      AssertionModel(kind: kind, target: target, expected: expected),
    ],
  ),
  res,
).single;

const _users = '''
{"data": {"items": [{"id": 1, "name": "Ada", "score": 1.5, "tags": []},
                    {"id": 2, "name": "Linus", "score": 2.0, "tags": null}],
          "total": 2, "next": null, "ok": true}}
''';

void main() {
  group('body matches pattern', () {
    test('passes on a match and says what matched', () {
      final r = _one(
        AssertKind.bodyMatches,
        _resp(body: '{"status":"active"}'),
        expected: r'"status":"(active|pending)"',
      );
      expect(r.pass, isTrue);
      expect(r.message, 'matched ""status":"active""');
    });

    test('fails without a match; flags in /…/ change the matching', () {
      final res = _resp(body: 'Hello\nWorld');
      expect(
        _one(AssertKind.bodyMatches, res, expected: 'hello').message,
        'no match in the body',
      );
      expect(
        _one(AssertKind.bodyMatches, res, expected: '/hello/i').pass,
        isTrue,
      );
      expect(
        _one(AssertKind.bodyMatches, res, expected: r'^World$').pass,
        isFalse,
      );
      expect(
        _one(AssertKind.bodyMatches, res, expected: r'/^World$/m').pass,
        isTrue,
      );
      expect(
        _one(AssertKind.bodyMatches, res, expected: '/Hello.World/s').pass,
        isTrue,
      );
    });

    test('an invalid or empty pattern is a clear failure', () {
      final bad = _one(
        AssertKind.bodyMatches,
        _resp(body: 'x'),
        expected: '(a',
      );
      expect(bad.pass, isFalse);
      expect(bad.message, startsWith('invalid pattern: '));
      final empty = _one(AssertKind.bodyMatches, _resp(body: 'x'));
      expect(empty.pass, isFalse);
      expect(empty.message, 'the pattern is empty');
    });

    test('reads only the first 1 MB of the body', () {
      final big = List<int>.filled(bodyPatternLimit + 10, 0x61)
        ..setRange(bodyPatternLimit, bodyPatternLimit + 3, utf8.encode('END'));
      final r = _one(
        AssertKind.bodyMatches,
        _resp(bytes: big),
        expected: 'END',
      );
      expect(r.pass, isFalse);
      expect(r.message, 'no match in the first 1 MB of the body');
      expect(
        _one(AssertKind.bodyMatches, _resp(bytes: big), expected: '^a+').pass,
        isTrue,
      );
    });
  });

  group('JSON field exists / does not exist', () {
    final res = _resp(body: _users);

    test('exists passes for any value, null included', () {
      final r = _one(AssertKind.jsonExists, res, target: 'data.next');
      expect(r.pass, isTrue);
      expect(r.message, 'found null at "data.next"');
      expect(
        _one(AssertKind.jsonExists, res, target: 'data.items[1].name').message,
        'found a string at "data.items[1].name"',
      );
      final missing = _one(AssertKind.jsonExists, res, target: 'data.prev');
      expect(missing.pass, isFalse);
      expect(missing.message, 'path "data.prev" not found');
    });

    test('does not exist is the opposite', () {
      expect(
        _one(AssertKind.jsonNotExists, res, target: 'data.prev').pass,
        isTrue,
      );
      final there = _one(AssertKind.jsonNotExists, res, target: 'data.items');
      expect(there.pass, isFalse);
      expect(there.message, 'found an array at "data.items"');
    });

    test('a body that is not JSON fails both', () {
      for (final k in [AssertKind.jsonExists, AssertKind.jsonNotExists]) {
        final r = _one(k, _resp(body: '<html>'), target: 'a');
        expect(r.pass, isFalse);
        expect(r.message, 'body is not valid JSON');
      }
    });
  });

  group('JSON field type is', () {
    final res = _resp(body: _users);
    String msg(String path, String type) =>
        _one(AssertKind.jsonType, res, target: path, expected: type).message;
    bool ok(String path, String type) =>
        _one(AssertKind.jsonType, res, target: path, expected: type).pass;

    test('each type name', () {
      expect(ok('data.items[0].name', 'string'), isTrue);
      expect(ok('data.items[0].id', 'integer'), isTrue);
      expect(ok('data.items[0].id', 'number'), isTrue);
      expect(ok('data.items[0].score', 'number'), isTrue);
      expect(ok('data.items[0].score', 'integer'), isFalse);
      // 2.0 has no fraction: an integer, as JSON Schema counts them.
      expect(ok('data.items[1].score', 'integer'), isTrue);
      expect(ok('data.ok', 'boolean'), isTrue);
      expect(ok('data', 'object'), isTrue);
      expect(ok('data.items', 'array'), isTrue);
      expect(ok('data.next', 'null'), isTrue);
      expect(ok('', 'object'), isTrue);
      expect(ok('data.items[1].tags', 'array, null'), isTrue);
    });

    test('messages', () {
      expect(msg('data.items[0].name', 'string'), 'is string');
      expect(
        msg('data.items[0].score', 'integer'),
        'expected integer, got number',
      );
      expect(
        msg('data.items[0].name', 'array|null'),
        'expected array or null, got string',
      );
      expect(msg('data.nope', 'string'), 'path "data.nope" not found');
      expect(
        msg('data', 'list'),
        'unknown type "list"; use string, number, integer, boolean, object, '
        'array or null',
      );
      expect(msg('data', ''), 'choose a type to expect');
    });
  });

  group('array length', () {
    final res = _resp(body: _users);
    AssertionResult len(AssertKind k, String path, String n) =>
        _one(k, res, target: path, expected: n);

    test('equals, at least, at most', () {
      expect(len(AssertKind.arrayLengthEquals, 'data.items', '2').pass, isTrue);
      final eq = len(AssertKind.arrayLengthEquals, 'data.items', '3');
      expect(eq.pass, isFalse);
      expect(eq.message, 'length is 2 (expected 3)');
      expect(
        len(AssertKind.arrayLengthAtLeast, 'data.items', '1').pass,
        isTrue,
      );
      final least = len(AssertKind.arrayLengthAtLeast, 'data.items', '5');
      expect(least.pass, isFalse);
      expect(least.message, 'length is 2 (expected at least 5)');
      expect(len(AssertKind.arrayLengthAtMost, 'data.items', '2').pass, isTrue);
      expect(
        len(AssertKind.arrayLengthAtMost, 'data.items', '1').message,
        'length is 2 (expected at most 1)',
      );
      expect(
        len(AssertKind.arrayLengthEquals, 'data.items[0].tags', '0').pass,
        isTrue,
      );
    });

    test('an empty path is a body that is a list', () {
      final list = _resp(body: '[1,2,3]');
      expect(
        _one(AssertKind.arrayLengthEquals, list, expected: '3').pass,
        isTrue,
      );
    });

    test('not an array, not a number, not there', () {
      expect(
        len(AssertKind.arrayLengthEquals, 'data.total', '2').message,
        'expected an array at "data.total", got an integer',
      );
      expect(
        len(AssertKind.arrayLengthEquals, 'data.items', 'two').message,
        '"two" is not a whole number',
      );
      expect(
        len(AssertKind.arrayLengthAtLeast, 'data.items', '-1').pass,
        isFalse,
      );
      expect(
        len(AssertKind.arrayLengthAtMost, 'data.gone', '1').message,
        'path "data.gone" not found',
      );
    });
  });

  group('headers', () {
    final res = _resp(
      headers: {
        'Cache-Control': ['max-age=60'],
        'Set-Cookie': ['sid=very-secret-session; Path=/'],
      },
    );

    test('header exists', () {
      expect(
        _one(AssertKind.headerExists, res, target: 'cache-control').pass,
        isTrue,
      );
      final r = _one(AssertKind.headerExists, res, target: 'ETag');
      expect(r.pass, isFalse);
      expect(r.message, 'header "ETag" is absent');
      expect(_one(AssertKind.headerExists, res).message, 'enter a header name');
    });

    test('header matches pattern', () {
      expect(
        _one(
          AssertKind.headerMatches,
          res,
          target: 'Cache-Control',
          expected: r'^max-age=\d+$',
        ).pass,
        isTrue,
      );
      final no = _one(
        AssertKind.headerMatches,
        res,
        target: 'Cache-Control',
        expected: 'no-store',
      );
      expect(no.pass, isFalse);
      expect(no.message, 'value is "max-age=60"');
      expect(
        _one(
          AssertKind.headerMatches,
          res,
          target: 'Cache-Control',
          expected: '[',
        ).message,
        startsWith('invalid pattern: '),
      );
      expect(
        _one(
          AssertKind.headerMatches,
          res,
          target: 'X-Nope',
          expected: '.',
        ).message,
        'header "X-Nope" is absent',
      );
    });

    test('credential header values are masked in messages', () {
      final r = _one(
        AssertKind.headerMatches,
        res,
        target: 'Set-Cookie',
        expected: 'nomatch',
      );
      expect(r.pass, isFalse);
      expect(r.message, isNot(contains('very-secret-session')));
      expect(r.message, contains('sid='));
      final c = _one(
        AssertKind.headerContains,
        res,
        target: 'Set-Cookie',
        expected: 'nomatch',
      );
      expect(c.message, isNot(contains('very-secret-session')));
    });
  });

  group('JSON schema', () {
    final res = _resp(body: _users);

    test('passes and fails with the problems listed', () {
      const schema = '''
{"type": "object", "required": ["data"],
 "properties": {"data": {"type": "object", "required": ["items", "total"],
   "properties": {"items": {"type": "array", "items": {"\$ref": "#/\$defs/user"}},
                  "total": {"type": "integer"}}}},
 "\$defs": {"user": {"type": "object", "required": ["id", "name"],
   "properties": {"id": {"type": "integer"}, "name": {"type": "string"}}}}}
''';
      expect(_one(AssertKind.jsonSchema, res, expected: schema).pass, isTrue);
      final strict = schema.replaceAll('"type": "string"', '"type": "integer"');
      final r = _one(AssertKind.jsonSchema, res, expected: strict);
      expect(r.pass, isFalse);
      expect(r.message, '2 problems with the schema');
      expect(r.details, hasLength(2));
      expect(r.details.first, contains('data.items[0].name'));
      expect(r.details.first, contains('expected integer'));
    });

    test('a path checks one value; YAML and boolean schemas work', () {
      expect(
        _one(
          AssertKind.jsonSchema,
          res,
          target: 'data.items',
          expected: 'type: array\nminItems: 2\n',
        ).pass,
        isTrue,
      );
      expect(_one(AssertKind.jsonSchema, res, expected: 'true').pass, isTrue);
      final no = _one(AssertKind.jsonSchema, res, expected: 'false');
      expect(no.pass, isFalse);
    });

    test('lists the first 10 problems and counts the rest', () {
      final many = _resp(
        body: jsonEncode([for (var i = 0; i < 25; i++) 'x$i']),
      );
      final r = _one(
        AssertKind.jsonSchema,
        many,
        expected: '{"type":"array","items":{"type":"integer"}}',
      );
      expect(r.pass, isFalse);
      expect(r.message, '25 problems with the schema');
      expect(r.details, hasLength(10));
      expect(r.moreDetails, 15);
      expect(r.detailLines.last, 'and 15 more');
    });

    test('a schema that does not parse is a clear failure', () {
      final r = _one(AssertKind.jsonSchema, res, expected: '{"type": ');
      expect(r.pass, isFalse);
      expect(r.message, startsWith('the schema is not valid: '));
      expect(
        _one(AssertKind.jsonSchema, res, expected: '[1, 2]').message,
        'the schema is not valid: a schema is a JSON object (or true or false)',
      );
      expect(
        _one(AssertKind.jsonSchema, res).message,
        'the schema is not valid: the schema is empty',
      );
      expect(
        _one(
          AssertKind.jsonSchema,
          _resp(body: 'nope'),
          expected: 'true',
        ).message,
        'body is not valid JSON',
      );
    });
  });

  group('old checks are unchanged', () {
    test('the original kinds keep their names and messages', () {
      expect(AssertKind.values.take(5).map((k) => k.name), [
        'statusEquals',
        'bodyContains',
        'jsonEquals',
        'headerContains',
        'timeBelow',
      ]);
      final res = _resp(
        body: '{"a":{"b":1}}',
        headers: {
          'Content-Type': ['application/json'],
        },
      );
      expect(
        _one(AssertKind.jsonEquals, res, target: 'a.b', expected: '1').message,
        'expected "1", got "1"',
      );
      expect(
        _one(
          AssertKind.headerContains,
          res,
          target: 'content-type',
          expected: 'json',
        ).message,
        'matched "application/json"',
      );
    });

    test('old saved JSON reads as before and new kinds round-trip', () {
      final old = AssertionModel.fromJson({
        'kind': 'jsonEquals',
        't': 'data.id',
        'x': '7',
        'e': false,
      });
      expect(old.kind, AssertKind.jsonEquals);
      expect(old.enabled, isFalse);
      // Saved before "e" existed.
      expect(AssertionModel.fromJson({'kind': 'timeBelow'}).enabled, isTrue);
      for (final k in AssertKind.values) {
        final a = AssertionModel(kind: k, target: 't', expected: 'x');
        final back = AssertionModel.fromJson(
          jsonDecode(jsonEncode(a.toJson())) as Map<String, dynamic>,
        );
        expect(back.kind, k);
        expect(back.target, 't');
        expect(back.expected, 'x');
      }
      // The JSON keeps its four keys.
      expect(AssertionModel(kind: AssertKind.jsonSchema).toJson().keys, [
        'kind',
        't',
        'x',
        'e',
      ]);
    });

    test('every kind is in the editor menu once', () {
      expect(assertKindMenu.toSet(), AssertKind.values.toSet());
      expect(assertKindMenu, hasLength(AssertKind.values.length));
    });
  });

  group('names and reports', () {
    test('checkName leaves schemas out and shortens long values', () {
      expect(
        checkName(
          AssertionModel(
            kind: AssertKind.jsonSchema,
            target: 'data',
            expected: '{"type": "object"}',
          ),
        ),
        'Matches JSON schema data',
      );
      expect(
        checkName(AssertionModel(kind: AssertKind.matchesSpec)),
        'Matches the OpenAPI spec',
      );
      expect(
        checkName(
          AssertionModel(kind: AssertKind.headerExists, target: 'ETag'),
        ),
        'Header exists ETag',
      );
      expect(
        checkName(
          AssertionModel(
            kind: AssertKind.arrayLengthAtLeast,
            target: 'items',
            expected: '2',
          ),
        ),
        'Array length at least items 2',
      );
      expect(
        checkName(
          AssertionModel(kind: AssertKind.bodyMatches, expected: 'a' * 200),
        ),
        hasLength(lessThan(110)),
      );
    });

    test('a skipped check does not count: status decides', () {
      final skipped = AssertionResult.skipped(
        AssertionModel(kind: AssertKind.matchesSpec),
        'no spec',
      );
      expect(skipped.pass, isTrue);
      expect(skipped.skipped, isTrue);
      final failing = ExecResult(
        response: _resp(status: 500),
        sent: RequestModel(),
        assertions: [skipped],
      );
      expect(failing.pass, isFalse);
      final fine = ExecResult(
        response: _resp(status: 200),
        sent: RequestModel(),
        assertions: [skipped],
      );
      expect(fine.pass, isTrue);
      final run = RunResult(
        request: RequestModel(),
        iteration: 1,
        response: _resp(status: 503),
        assertions: [skipped],
        at: DateTime.now(),
      );
      expect(run.pass, isFalse);
    });

    test('the docs list every kind, a schema on one line', () {
      final c = CollectionModel(
        name: 'Docs',
        libraries: {'auth': 'module.exports = {}', '@team/util': ''},
        requests: [
          RequestModel(
            name: 'List',
            url: 'https://api.test/items',
            assertions: [
              AssertionModel(
                kind: AssertKind.jsonSchema,
                expected: '{\n  "type":\n    "array"\n}',
              ),
              AssertionModel(kind: AssertKind.headerExists, target: 'ETag'),
              AssertionModel(kind: AssertKind.matchesSpec),
            ],
          ),
        ],
      );
      final md = buildCollectionMarkdown(c);
      expect(md, contains('Matches JSON schema'));
      expect(md, contains('{ "type": "array" }'));
      expect(md, contains('Header exists'));
      expect(md, contains('Matches the OpenAPI spec'));
      expect(md, contains('Script libraries'));
      expect(md, contains('@team/util'));
      expect(md, isNot(contains('module.exports')));
    });
  });

  group('Postman export', () {
    test('new checks become pm.test code; the contract check is noted', () {
      final c = CollectionModel(
        name: 'Export',
        libraries: {'auth': 'module.exports = 1;'},
        requests: [
          RequestModel(
            name: 'R',
            url: 'https://api.test/r',
            assertions: [
              AssertionModel(kind: AssertKind.bodyMatches, expected: '/ok/i'),
              AssertionModel(kind: AssertKind.jsonExists, target: 'data.id'),
              AssertionModel(kind: AssertKind.jsonNotExists, target: 'data.pw'),
              AssertionModel(
                kind: AssertKind.jsonType,
                target: 'data.id',
                expected: 'integer',
              ),
              AssertionModel(
                kind: AssertKind.arrayLengthAtLeast,
                target: 'items',
                expected: '1',
              ),
              AssertionModel(kind: AssertKind.headerExists, target: 'ETag'),
              AssertionModel(
                kind: AssertKind.headerMatches,
                target: 'Age',
                expected: r'^\d+$',
              ),
              AssertionModel(
                kind: AssertKind.jsonSchema,
                expected: '{"type":"object"}',
              ),
              AssertionModel(kind: AssertKind.matchesSpec),
              AssertionModel(kind: AssertKind.bodyMatches, expected: '('),
            ],
          ),
        ],
      );
      final out = buildPostmanCollection(c);
      final doc = jsonDecode(out.json) as Map;
      final item = (doc['item'] as List).single as Map;
      final script = ((item['event'] as List).single as Map)['script'] as Map;
      final code = (script['exec'] as List).join('\n');
      expect(code, contains('to.match(new RegExp("ok", "i"))'));
      expect(code, contains('.to.not.equal(undefined)'));
      expect(code, contains('Number.isInteger(value)'));
      expect(code, contains('with.lengthOf.at.least(1)'));
      expect(code, contains('pm.response.to.have.header("ETag")'));
      expect(code, contains(r'new RegExp("^\\d+$")'));
      expect(code, contains('to.have.jsonSchema({"type":"object"})'));
      expect(out.notes.join('\n'), contains('"Matches the OpenAPI spec"'));
      expect(out.notes.join('\n'), contains('1 test(s) were left out'));
      expect(
        out.notes.join('\n'),
        contains('1 script library was left out (auth)'),
      );
      expect(out.json, isNot(contains('module.exports')));
    });
  });

  group('Postman export runs', () {
    late ScriptEngine engine;
    setUpAll(() => engine = createScriptEngine()!);
    tearDownAll(() => engine.dispose());

    /// The exported test script of [a], run on [res] by the real engine.
    Future<ScriptOutcome> exported(List<AssertionModel> a, ResponseData res) {
      final doc =
          jsonDecode(
                buildPostmanCollection(
                  CollectionModel(
                    name: 'E',
                    requests: [RequestModel(name: 'R', assertions: a)],
                  ),
                ).json,
              )
              as Map;
      final item = (doc['item'] as List).single as Map;
      final script = ((item['event'] as List).single as Map)['script'] as Map;
      return engine.run(
        [ScriptSource((script['exec'] as List).join('\n'), 'Request R')],
        ScriptContext(
          phase: ScriptPhase.test,
          request: RequestModel(name: 'R', url: 'https://api.test/r'),
          response: res,
          scopes: VarScopes(),
          info: const ScriptInfo(requestName: 'R', requestId: 'r'),
          timeoutMs: 5000,
        ),
      );
    }

    final checks = [
      AssertionModel(kind: AssertKind.bodyMatches, expected: '/"NAME"/i'),
      AssertionModel(kind: AssertKind.jsonExists, target: 'data.items[0].id'),
      AssertionModel(kind: AssertKind.jsonNotExists, target: 'data.secret'),
      AssertionModel(
        kind: AssertKind.jsonType,
        target: 'data.items[1].score',
        expected: 'integer',
      ),
      AssertionModel(
        kind: AssertKind.arrayLengthAtLeast,
        target: 'data.items',
        expected: '2',
      ),
      AssertionModel(
        kind: AssertKind.arrayLengthEquals,
        target: 'data.items',
        expected: '2',
      ),
      AssertionModel(kind: AssertKind.headerExists, target: 'ETag'),
      AssertionModel(
        kind: AssertKind.headerMatches,
        target: 'Cache-Control',
        expected: r'^max-age=\d+$',
      ),
      AssertionModel(
        kind: AssertKind.jsonSchema,
        target: 'data',
        expected: '{"type": "object", "required": ["items", "total"]}',
      ),
    ];

    test('pass in the sandbox where the app\'s checks pass', () async {
      final res = _resp(
        body: _users,
        headers: {
          'content-type': ['application/json'],
          'etag': ['"v1"'],
          'cache-control': ['max-age=60'],
        },
      );
      final app = evaluateAssertions(RequestModel(assertions: checks), res);
      expect(app.every((a) => a.pass), isTrue);
      final out = await exported(checks, res);
      expect(out.error, isNull);
      expect(out.tests, hasLength(checks.length));
      for (final t in out.tests) {
        expect(t.pass, isTrue, reason: '${t.name}: ${t.error}');
      }
    });

    test('fail in the sandbox where the app\'s checks fail', () async {
      final res = _resp(
        body: '{"data": {"items": [], "secret": 1}}',
        headers: {
          'content-type': ['application/json'],
          'cache-control': ['no-store'],
        },
      );
      final app = evaluateAssertions(RequestModel(assertions: checks), res);
      expect(app.every((a) => !a.pass), isTrue);
      final out = await exported(checks, res);
      expect(out.tests, hasLength(checks.length));
      for (final t in out.tests) {
        expect(t.pass, isFalse, reason: t.name);
      }
    });
  });
}
