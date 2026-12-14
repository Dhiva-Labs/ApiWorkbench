import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/cli/cli.dart';
import 'package:api_workbench/cli/report.dart';
import 'package:api_workbench/cli/reporter_summary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _petstore = '''
openapi: 3.0.3
info:
  title: Pet Store
  version: 1.0.0
servers:
  - url: "{{baseUrl}}"
paths:
  /pets:
    get:
      tags: [pets]
      summary: List pets
      responses:
        "200":
          description: ok
  /stores:
    get:
      tags: [stores]
      summary: List stores
      responses:
        "200":
          description: ok
''';

String _workspace({String token = 'sup3r-secret-token'}) => jsonEncode({
  'app': 'apiworkbench',
  'format': 1,
  'collections': [
    {
      'name': 'Shop',
      'requests': [
        {
          'name': 'List | items',
          'method': 'GET',
          'url': '{{base}}/items',
          'headers': [
            {'k': 'X-Token', 'v': token},
          ],
        },
      ],
    },
  ],
  'environments': [
    {
      'name': 'prod',
      'variables': [
        {'k': 'base', 'v': 'http://127.0.0.1:1'},
        {'k': 'token', 'v': token, 'secret': true},
      ],
    },
  ],
});

StepResult _step({
  String name = 'Get',
  List<CheckOutcome> tests = const [],
  int status = 200,
  String? error,
}) => StepResult(
  iteration: 1,
  id: name,
  name: name,
  folder: 'Users',
  method: 'GET',
  url: 'http://x/y',
  at: DateTime.utc(2026, 1, 1),
  status: status,
  tests: tests,
  error: error,
);

RunReport _report(List<StepResult> steps) => RunReport(
  collectionId: 'c',
  collectionName: 'Shop',
  environmentName: 'staging',
  startedAt: DateTime.utc(2026, 1, 1),
  durationMs: 1500,
  iterationsPlanned: 1,
  steps: steps,
  bailed: false,
);

void main() {
  late Directory dir;
  late HttpServer server;
  late String base;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aw_cli_cmd_');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final res = req.response..headers.contentType = ContentType.json;
      if (req.uri.path == '/stores') {
        res.statusCode = 500;
        res.write('{"error":"boom"}');
      } else {
        res.write('[]');
      }
      await res.close();
    });
  });
  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  String file(String name, String text) {
    final f = File(p.join(dir.path, name))..writeAsStringSync(text);
    return f.path;
  }

  Future<({int code, String out, String err})> cli(
    List<String> args, {
    Map<String, String> env = const {},
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      args,
      out: out,
      err: err,
      engineFactory: () => null,
      env: env,
      isTerminal: false,
    );
    return (code: code, out: '$out', err: '$err');
  }

  group('help', () {
    test('the top help lists the commands, each command has its own', () async {
      final top = await cli(['--help']);
      expect(top.code, 0);
      expect(top.out, contains('docs   Write documentation'));
      expect(top.out, contains('run    Run a collection'));
      final docs = await cli(['docs', '--help']);
      expect(docs.code, 0);
      expect(docs.out, contains('apiworkbench-cli docs <file>'));
      expect(docs.out, contains('--languages'));
      expect(docs.out, isNot(contains('--iteration-data')));
      final run = await cli(['run', '-h']);
      expect(run.out, contains('--reporter-summary-export'));
      expect(run.out, isNot(contains('apiworkbench-cli docs <file>')));
    });
  });

  group('docs', () {
    test('writes a site from an OpenAPI file', () async {
      final spec = file('petstore.yaml', _petstore);
      final out = p.join(dir.path, 'site');
      final r = await cli(['docs', spec, '-o', out]);
      expect(r.code, 0, reason: r.err);
      expect(File(p.join(out, 'index.html')).existsSync(), isTrue);
      expect(File(p.join(out, 'style.css')).existsSync(), isTrue);
      final index = File(p.join(out, 'index.html')).readAsStringSync();
      expect(index, contains('Pet Store'));
      expect(r.out, contains('Wrote'));
    });

    test('writes zip, html and markdown', () async {
      final spec = file(
        'petstore.json',
        jsonEncode({
          'openapi': '3.0.0',
          'info': {'title': 'Pets', 'version': '1'},
          'paths': {
            '/pets': {
              'get': {
                'summary': 'List',
                'responses': {
                  '200': {'description': 'ok'},
                },
              },
            },
          },
        }),
      );
      final zip = p.join(dir.path, 'a.zip');
      expect((await cli(['docs', spec, '-f', 'zip', '-o', zip])).code, 0);
      expect(File(zip).readAsBytesSync().sublist(0, 2), [0x50, 0x4b]);
      final html = p.join(dir.path, 'a.html');
      expect((await cli(['docs', spec, '-f', 'html', '-o', html])).code, 0);
      expect(File(html).readAsStringSync(), contains('<html'));
      final md = p.join(dir.path, 'a.md');
      expect(
        (await cli([
          'docs',
          spec,
          '-f',
          'markdown',
          '-o',
          md,
          '--title',
          'My API',
        ])).code,
        0,
      );
      expect(File(md).readAsStringSync(), contains('My API'));
      // A folder as the output gets a file named after the collection.
      final into = Directory(p.join(dir.path, 'into'))..createSync();
      expect(
        (await cli(['docs', spec, '-f', 'markdown', '-o', into.path])).code,
        0,
      );
      expect(into.listSync().single.path, endsWith('.md'));
    });

    test('--languages narrows the samples', () async {
      final spec = file('petstore.yaml', _petstore);
      final all = p.join(dir.path, 'all.md');
      final none = p.join(dir.path, 'none.md');
      await cli(['docs', spec, '-f', 'markdown', '-o', all, '-l', 'curl']);
      await cli(['docs', spec, '-f', 'markdown', '-o', none, '-l', 'none']);
      expect(File(all).readAsStringSync(), contains('curl'));
      expect(File(none).readAsStringSync(), isNot(contains('curl')));
      final bad = await cli(['docs', spec, '-l', 'cobol']);
      expect(bad.code, 2);
      expect(bad.err, contains('Unknown language "cobol"'));
    });

    test('masks secret values and never prints environment values', () async {
      final ws = file('ws.json', _workspace());
      final out = p.join(dir.path, 'site');
      final r = await cli(['docs', ws, '-e', 'prod', '-o', out]);
      expect(r.code, 0, reason: r.err);
      for (final f in Directory(out).listSync(recursive: true)) {
        if (f is! File) continue;
        final text = f.readAsStringSync();
        expect(text, isNot(contains('sup3r-secret-token')), reason: f.path);
        expect(text, isNot(contains('127.0.0.1:1')), reason: f.path);
      }
      final page = File(
        Directory(out)
            .listSync(recursive: true)
            .firstWhere((f) => f.path.contains('req-'))
            .path,
      ).readAsStringSync();
      expect(page, contains('••••••'));
      final md = p.join(dir.path, 'o.md');
      await cli(['docs', ws, '-f', 'markdown', '-o', md]);
      expect(
        File(md).readAsStringSync(),
        isNot(contains('sup3r-secret-token')),
      );
    });

    test('exit codes: usage 2, load errors 1', () async {
      expect((await cli(['docs'])).code, 2);
      expect((await cli(['docs', 'a', 'b'])).code, 2);
      expect((await cli(['docs', 'x', '-f', 'pdf'])).code, 2);
      final missing = await cli(['docs', p.join(dir.path, 'nope.json')]);
      expect(missing.code, 1);
      expect(missing.err, contains('Cannot read'));
      final junk = await cli(['docs', file('junk.json', '{"a":1}')]);
      expect(junk.code, 1);
      expect(junk.err, isNotEmpty);
      final yaml = await cli(['docs', file('bad.yaml', 'openapi: [3\n')]);
      expect(yaml.code, 1);
      expect(yaml.err, contains('YAML'));
    });

    test('refuses an output folder that is a file', () async {
      final spec = file('petstore.yaml', _petstore);
      final blocker = file('blocker', 'x');
      final r = await cli(['docs', spec, '-o', blocker]);
      expect(r.code, 1);
      expect(r.err, contains('is a file'));
    });
  });

  group('run from OpenAPI', () {
    test('runs the spec, with a note, and --folder picks a tag', () async {
      final spec = file('petstore.yaml', _petstore);
      final pets = await cli([
        'run', spec, '--env-var', 'baseUrl=$base', '--no-color', //
      ]);
      expect(pets.err, contains('OpenAPI document'));
      expect(pets.code, 1, reason: '/stores answers 500');
      final only = await cli([
        'run', spec, '--env-var', 'baseUrl=$base', '--folder', 'pets', //
        '--no-color',
      ]);
      expect(only.code, 0, reason: only.out + only.err);
      expect(only.out, contains('List pets'));
      expect(only.out, isNot(contains('List stores')));
    });
  });

  group('summary reporter', () {
    String ws() => file(
      'run.json',
      jsonEncode({
        'app': 'apiworkbench',
        'format': 1,
        'collections': [
          {
            'name': 'Sum',
            'requests': [
              {'name': 'Ok', 'method': 'GET', 'url': '$base/ok'},
              {'name': 'Bad | one', 'method': 'GET', 'url': '$base/stores'},
            ],
          },
        ],
        'environments': [],
      }),
    );

    test('--reporter-summary-export writes Markdown', () async {
      final out = p.join(dir.path, 'sub', 'summary.md');
      final r = await cli([
        'run', ws(), '-r', 'cli,summary', '--reporter-summary-export', out, //
        '--no-color',
      ]);
      expect(r.code, 1);
      final md = File(out).readAsStringSync();
      expect(md, contains('- failed'));
      expect(md, contains('| Requests | 2 | 1 |'));
      expect(md, contains(r'Bad \| one'));
      expect(md, contains('Failed checks'));
    });

    test('appends to GITHUB_STEP_SUMMARY when no path is given', () async {
      final target = file('step.md', 'earlier\n');
      final env = {'GITHUB_STEP_SUMMARY': target};
      await cli(['run', ws(), '-r', 'summary'], env: env);
      await cli(['run', ws(), '-r', 'summary'], env: env);
      final text = File(target).readAsStringSync();
      expect(text, startsWith('earlier\n'));
      expect(RegExp('## ApiWorkbench').allMatches(text).length, 2);
    });

    test('an explicit path wins over GITHUB_STEP_SUMMARY', () async {
      final target = file('step.md', '');
      final out = p.join(dir.path, 'mine.md');
      await cli(
        ['run', ws(), '--reporter-summary-export', out],
        env: {'GITHUB_STEP_SUMMARY': target},
      );
      expect(File(out).existsSync(), isTrue);
      expect(File(target).readAsStringSync(), isEmpty);
    });

    test('renderSummary escapes and masks', () {
      final md = renderSummary(
        _report([
          _step(
            name: 'A|B\nC <b>',
            tests: const [
              CheckOutcome('check | x', false, 'line1\nline2 tok-999 `code`'),
            ],
          ),
          _step(name: 'Down', error: 'connect failed for tok-999'),
        ]),
        secrets: ['tok-999'],
      );
      expect(md, isNot(contains('tok-999')));
      expect(md, contains('••••••'));
      expect(md, contains(r'A\|B C &lt;b&gt;'));
      expect(md, contains(r'check \| x'));
      expect(md, contains('line1 line2'));
      // Every table row has the same number of unescaped pipes.
      final rows = md
          .split('\n')
          .where((l) => l.startsWith('| ') && l.contains('GET'));
      for (final row in rows) {
        expect(RegExp(r'(?<!\\)\|').allMatches(row).length, 4, reason: row);
      }
      expect(md, contains('Duration: 1.5s'));
    });

    test('a passing run lists no failures and a long list is cut', () {
      final ok = renderSummary(_report([_step()]));
      expect(ok, contains('- passed'));
      expect(ok, isNot(contains('Failed checks')));
      final many = renderSummary(
        _report([for (var i = 0; i < 60; i++) _step(name: 'r$i', status: 500)]),
      );
      expect(many, contains('and 10 more.'));
    });
  });
}
