import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/cli/cli.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/temp_dir.dart';

/// `--openapi` and `--contract` against a local server.
const _spec = '''
openapi: 3.0.3
info: {title: Pets, version: "1"}
paths:
  /pets/{id}:
    get:
      parameters:
        - {name: id, in: path, required: true, schema: {type: integer}, example: 7}
      responses:
        "200":
          description: ok
          content:
            application/json:
              schema:
                type: object
                required: [id, name]
                properties:
                  id: {type: integer}
                  name: {type: string}
''';

void main() {
  late HttpServer server;
  late String base;
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aw_cli_contract_');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final res = req.response..headers.contentType = ContentType.json;
      switch (req.uri.path) {
        case '/pets/7':
          res.write('{"id": 7, "name": "Rex"}');
        case '/pets/8':
          res.write('{"id": "8", "nick": "Bad"}');
        case '/boom':
          res.statusCode = 500;
          res.write('{"error": "boom"}');
        default:
          res.write('{"ok": true}');
      }
      await res.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await deleteTempDir(dir);
  });

  String file(String name, String text) {
    final f = File(p.join(dir.path, name))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text);
    return f.path;
  }

  Future<({int code, String out, String err})> cli(List<String> args) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      args,
      out: out,
      err: err,
      engineFactory: () => null,
      // Unicode glyphs on every platform (Windows Terminal sets this).
      env: const {'WT_SESSION': 'test'},
      isTerminal: false,
    );
    return (code: code, out: '$out', err: '$err');
  }

  final spec = AssertionModel(kind: AssertKind.matchesSpec);

  String workspace(List<RequestModel> requests) => file(
    'ws.json',
    buildWorkspaceJson(
      [CollectionModel(name: 'Pets', requests: requests)],
      [
        EnvironmentModel(
          name: 'Local',
          variables: [KV(key: 'base', value: base)],
        ),
      ],
    ),
  );

  Map<String, dynamic> jsonReport(String path) =>
      jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

  test('a response that matches the spec passes', () async {
    file('openapi.yaml', _spec);
    final ws = workspace([
      RequestModel(name: 'Good', url: '{{base}}/pets/7', assertions: [spec]),
    ]);
    final report = p.join(dir.path, 'out.json');
    final r = await cli([
      'run',
      ws,
      '-e',
      'Local',
      '--working-dir',
      dir.path,
      '--openapi',
      'openapi.yaml',
      '-r',
      'cli,json',
      '--reporter-json-export',
      report,
    ]);
    expect(r.code, 0, reason: '${r.out}\n${r.err}');
    expect(r.out, contains('Matches the OpenAPI spec'));
    final check =
        ((jsonReport(report)['executions'] as List).single as Map)['assertions']
            as List;
    expect(check.single, containsPair('passed', true));
    expect(
      (check.single as Map)['message'],
      'matches GET /pets/{id} (200, application/json)',
    );
  });

  test('a response that does not match fails with its problems', () async {
    file('openapi.yaml', _spec);
    final ws = workspace([
      RequestModel(name: 'Bad', url: '{{base}}/pets/8', assertions: [spec]),
    ]);
    final report = p.join(dir.path, 'out.json');
    final r = await cli([
      'run',
      ws,
      '-e',
      'Local',
      '--working-dir',
      dir.path,
      '--openapi',
      'openapi.yaml',
      '-r',
      'cli,json',
      '--reporter-json-export',
      report,
    ]);
    expect(r.code, 1, reason: '${r.out}\n${r.err}');
    expect(r.out, contains('2 problems with GET /pets/{id}'));
    expect(r.out, contains('body.id'));
    expect(r.out, contains('body.name'));
    final a =
        (((jsonReport(report)['executions'] as List).single
                        as Map)['assertions']
                    as List)
                .single
            as Map;
    expect(a['passed'], isFalse);
    expect((a['details'] as List).join('\n'), contains('body.name'));
  });

  test('--contract checks every request', () async {
    file('openapi.yaml', _spec);
    final ws = workspace([
      RequestModel(name: 'Good', url: '{{base}}/pets/7'),
      RequestModel(name: 'Bad', url: '{{base}}/pets/8'),
      RequestModel(name: 'Unknown', url: '{{base}}/owners'),
    ]);
    final r = await cli([
      'run',
      ws,
      '-e',
      'Local',
      '--working-dir',
      dir.path,
      '--openapi',
      'openapi.yaml',
      '--contract',
    ]);
    expect(r.code, 1);
    expect(r.out, contains('2 problems with GET /pets/{id}'));
    // A request the spec does not describe fails; it never passes.
    expect(r.out, contains('no path in the document matches GET /owners'));
    expect(RegExp('Matches the OpenAPI spec').allMatches(r.out).length, 3 + 2);
  });

  test('without a spec the check is skipped, and the status decides', () async {
    final ws = workspace([
      RequestModel(name: 'Fine', url: '{{base}}/pets/7'),
      RequestModel(name: 'Broken', url: '{{base}}/boom'),
    ]);
    final junit = p.join(dir.path, 'out.xml');
    final json = p.join(dir.path, 'out.json');
    final r = await cli([
      'run',
      ws,
      '-e',
      'Local',
      '--contract',
      '-r',
      'cli,junit,json',
      '--reporter-junit-export',
      junit,
      '--reporter-json-export',
      json,
    ]);
    // The 500 still fails the run: a skipped check is not a pass.
    expect(r.code, 1, reason: r.out);
    expect(r.err, contains('--contract needs a spec'));
    expect(r.out, contains('(skipped: No OpenAPI spec'));
    expect(r.out, contains('2 assertions skipped'));
    final xml = File(junit).readAsStringSync();
    expect(xml, contains('<skipped message="No OpenAPI spec'));
    expect(xml, contains('StatusError'));
    final runs = jsonReport(json)['executions'] as List;
    expect((runs[0] as Map)['passed'], isTrue);
    expect((runs[1] as Map)['passed'], isFalse);
    final a = ((runs[0] as Map)['assertions'] as List).single as Map;
    expect(a['skipped'], isTrue);
    expect(a['passed'], isTrue, reason: 'a skipped check never fails');
    // Skipped checks are counted apart from the ones that ran.
    final counts = (jsonReport(json)['summary'] as Map)['assertions'] as Map;
    expect(counts['total'], 0);
    expect(counts['failed'], 0);
    expect(counts['skipped'], 2);
  });

  test('--openapi is read from the working directory only', () async {
    final outside = await Directory.systemTemp.createTemp('aw_cli_spec_');
    addTearDown(() => deleteTempDir(outside));
    final specPath = p.join(outside.path, 'openapi.yaml');
    File(specPath).writeAsStringSync(_spec);
    final ws = workspace([
      RequestModel(name: 'Good', url: '{{base}}/pets/7', assertions: [spec]),
    ]);
    final refused = await cli([
      'run',
      ws,
      '-e',
      'Local',
      '--working-dir',
      dir.path,
      '--openapi',
      specPath,
    ]);
    expect(refused.code, 2);
    expect(refused.err, contains('outside the working directory'));

    final allowed = await cli([
      'run',
      ws,
      '-e',
      'Local',
      '--working-dir',
      dir.path,
      '--openapi',
      specPath,
      '--insecure-file-read',
    ]);
    expect(allowed.code, 0, reason: '${allowed.out}\n${allowed.err}');
  });

  test('a spec that is missing or not a spec stops the run', () async {
    final ws = workspace([RequestModel(name: 'Good', url: '{{base}}/pets/7')]);
    final missing = await cli([
      'run',
      ws,
      '--working-dir',
      dir.path,
      '--openapi',
      'nope.yaml',
    ]);
    expect(missing.code, 2);
    expect(missing.err, contains('nope.yaml does not exist'));

    file('notes.yaml', 'hello: world\n');
    final wrong = await cli([
      'run',
      ws,
      '--working-dir',
      dir.path,
      '--openapi',
      'notes.yaml',
    ]);
    expect(wrong.code, 2);
    expect(wrong.err, contains('notes.yaml'));
  });

  test('an OpenAPI file run with --contract is its own spec', () async {
    final specFile = file('openapi.yaml', _spec);
    final r = await cli([
      'run',
      specFile,
      '--env-var',
      'baseUrl=$base',
      '--contract',
    ]);
    expect(r.code, 0, reason: '${r.out}\n${r.err}');
    expect(r.out, contains('GET http://127.0.0.1:${server.port}/pets/7'));
    expect(r.out, contains('✓ Matches the OpenAPI spec'));
  });

  test('--openapi without any contract test warns', () async {
    file('openapi.yaml', _spec);
    final ws = workspace([RequestModel(name: 'Good', url: '{{base}}/pets/7')]);
    final r = await cli([
      'run',
      ws,
      '-e',
      'Local',
      '--working-dir',
      dir.path,
      '--openapi',
      'openapi.yaml',
    ]);
    expect(r.code, 0);
    expect(r.err, contains('add --contract'));
  });

  test('help lists both options', () async {
    final r = await cli(['run', '--help']);
    expect(r.out, contains('--openapi'));
    expect(r.out, contains('--contract'));
  });
}
