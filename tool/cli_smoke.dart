// Smoke test for a built apiworkbench-cli, on any platform:
//
//   dart tool/cli_smoke.dart <path to apiworkbench-cli[.exe|.cmd]>
//
// Starts a throwaway HTTP server on 127.0.0.1, runs a small collection against
// it with an environment file and a CSV data file, and checks the exit codes
// (0 passed, 1 failed, 2 wrong arguments), the json, junit and summary
// reports, a test script (so the program found its script engine), running
// and documenting an OpenAPI file.
// Plain Dart with no package imports, so CI can run it with the Flutter SDK's
// dart before and after packaging.
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln('usage: dart tool/cli_smoke.dart <apiworkbench-cli>');
    exit(2);
  }
  final exe = args.single;
  final viaShell = exe.toLowerCase().endsWith('.cmd');

  Future<ProcessResult> cli(List<String> a) =>
      Process.run(exe, a, runInShell: viaShell);

  void check(bool ok, String what, [ProcessResult? r]) {
    if (ok) {
      stdout.writeln('ok   $what');
      return;
    }
    stderr.writeln('FAIL $what');
    if (r != null) {
      stderr.writeln('exit code ${r.exitCode}\n${r.stdout}\n${r.stderr}');
    }
    exitCode = 1;
  }

  final version = await cli(['--version']);
  check(
    version.exitCode == 0 &&
        RegExp(r'^\d+\.\d+\.\d+').hasMatch('${version.stdout}'.trim()),
    '--version prints a version (${'${version.stdout}'.trim()})',
    version,
  );

  // GET /ping gives a token; GET /users/<id> needs it back in X-Token and
  // answers 404 for the id 404.
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final path = req.uri.path;
    final res = req.response..headers.contentType = ContentType.json;
    if (path == '/ping') {
      res.write('{"ok":true,"token":"tok-123"}');
    } else if (path.startsWith('/users/') &&
        req.headers.value('x-token') == 'tok-123') {
      final id = path.substring('/users/'.length);
      if (id == '404') {
        res.statusCode = 404;
        res.write('{"error":"not found"}');
      } else {
        res.write('{"id":"$id","name":"user $id"}');
      }
    } else {
      res.statusCode = 401;
      res.write('{"error":"no token"}');
    }
    await res.close();
  });

  final dir = Directory.systemTemp.createTempSync('aw_cli_smoke_');
  try {
    String write(String name, String text) {
      final f = File('${dir.path}${Platform.pathSeparator}$name')
        ..writeAsStringSync(text);
      return f.path;
    }

    Map<String, Object?> assertion(String kind, String target, String want) => {
      'kind': kind,
      't': target,
      'x': want,
      'e': true,
    };
    final collection = write(
      'workspace.json',
      jsonEncode({
        'app': 'apiworkbench',
        'format': 1,
        'collections': [
          {
            'name': 'Smoke',
            'requests': [
              {
                'name': 'Ping',
                'method': 'GET',
                'url': '{{base}}/ping',
                'assertions': [
                  assertion('statusEquals', '', '200'),
                  assertion('jsonEquals', 'ok', 'true'),
                ],
                'captures': {'token': 'body.token'},
              },
              {
                'name': 'Get user',
                'method': 'GET',
                'url': '{{base}}/users/{{id}}',
                'folder': 'Users',
                'headers': [
                  {'k': 'X-Token', 'v': '{{token}}'},
                ],
                'assertions': [assertion('statusEquals', '', '200')],
              },
            ],
          },
        ],
        'environments': [],
      }),
    );
    final env = write(
      'env.json',
      jsonEncode({
        'name': 'smoke',
        'values': [
          {'key': 'base', 'value': 'http://127.0.0.1:${server.port}'},
        ],
      }),
    );
    final good = write('good.csv', 'id,name\n1,Ada\n2,"Linus, T"\n');
    final bad = write('bad.csv', 'id,name\n1,Ada\n404,Missing\n');
    final jsonOut = '${dir.path}${Platform.pathSeparator}report.json';
    final xmlOut = '${dir.path}${Platform.pathSeparator}report.xml';

    final pass = await cli([
      'run',
      collection,
      '-e',
      env,
      '-d',
      good,
      '--no-color',
      '-r',
      'cli,json,junit',
      '--reporter-json-export',
      jsonOut,
      '--reporter-junit-export',
      xmlOut,
    ]);
    check(pass.exitCode == 0, 'a passing run exits 0', pass);
    check('${pass.stdout}'.contains('Get user'), 'the cli reporter lists it');
    final report =
        jsonDecode(File(jsonOut).readAsStringSync()) as Map<String, dynamic>;
    final summary = report['summary'] as Map<String, dynamic>;
    check(
      (summary['iterations'] as Map)['executed'] == 2 &&
          (summary['requests'] as Map)['executed'] == 4 &&
          (summary['assertions'] as Map)['total'] == 6 &&
          (summary['assertions'] as Map)['failed'] == 0,
      'the json report counts 2 iterations, 4 requests, 6 assertions',
    );
    final xml = File(xmlOut).readAsStringSync();
    check(
      xml.contains('<testsuites') && xml.contains('failures="0"'),
      'the junit report has no failures',
    );

    final fail = await cli([
      'run', collection, '-e', env, '-d', bad, '--no-color', //
    ]);
    check(fail.exitCode == 1, 'a run with a failing request exits 1', fail);

    // The job summary, written to the file GITHUB_STEP_SUMMARY names.
    final stepSummary = write('step-summary.md', '');
    final sum = await Process.run(
      exe,
      ['run', collection, '-e', env, '-d', good, '-r', 'summary'],
      runInShell: viaShell,
      environment: {'GITHUB_STEP_SUMMARY': stepSummary},
    );
    check(sum.exitCode == 0, 'the summary reporter run exits 0', sum);
    final md = File(stepSummary).readAsStringSync();
    check(
      md.contains('## ApiWorkbench: Smoke - passed') &&
          md.contains('| Requests | 4 | 0 |'),
      'the summary is appended to GITHUB_STEP_SUMMARY',
    );

    // A test script runs: the program found its script engine (the native
    // library and the assets/js files) from wherever it was started.
    final scripted = write(
      'scripted.json',
      jsonEncode({
        'app': 'apiworkbench',
        'format': 1,
        'collections': [
          {
            'name': 'Scripted',
            'requests': [
              {
                'name': 'Ping',
                'method': 'GET',
                'url': '{{base}}/ping',
                'testScript':
                    "pm.test('ok is true', () => "
                    'pm.expect(pm.response.json().ok).to.eql(true));',
              },
            ],
          },
        ],
        'environments': [],
      }),
    );
    final scriptOut = '${dir.path}${Platform.pathSeparator}scripted-out.json';
    final scriptRun = await cli([
      'run',
      scripted,
      '-e',
      env,
      '--no-color',
      '-r',
      'cli,json',
      '--reporter-json-export',
      scriptOut,
    ]);
    check(
      scriptRun.exitCode == 0,
      'a run with a test script exits 0',
      scriptRun,
    );
    final scriptTests = File(scriptOut).existsSync()
        ? ((jsonDecode(File(scriptOut).readAsStringSync())
                  as Map<String, dynamic>)['summary']
              as Map<String, dynamic>)['tests']
        : null;
    check(
      scriptTests is Map &&
          scriptTests['total'] == 1 &&
          scriptTests['failed'] == 0,
      'the test script ran and its test passed',
      scriptRun,
    );
    final noScripts = await cli([
      'run', scripted, '-e', env, '--no-color', '--no-scripts', //
    ]);
    check(
      noScripts.exitCode == 0 && '${noScripts.stderr}'.contains('--no-scripts'),
      '--no-scripts skips the scripts with a warning',
      noScripts,
    );

    // An OpenAPI file runs as a collection and gets documentation.
    final spec = write(
      'spec.json',
      jsonEncode({
        'openapi': '3.0.0',
        'info': {'title': 'Spec', 'version': '1'},
        'paths': {
          '/ping': {
            'get': {
              'tags': ['health'],
              'summary': 'Ping',
              'responses': {
                '200': {'description': 'ok'},
              },
            },
          },
        },
      }),
    );
    final specRun = await cli([
      'run',
      spec,
      '--env-var',
      'baseUrl=http://127.0.0.1:${server.port}',
      '--folder',
      'health',
      '--no-color',
    ]);
    check(
      specRun.exitCode == 0 && '${specRun.stdout}'.contains('Ping'),
      'run <openapi file> sends the spec\'s requests',
      specRun,
    );
    final site = '${dir.path}${Platform.pathSeparator}site';
    final docs = await cli(['docs', spec, '-o', site]);
    check(
      docs.exitCode == 0 &&
          File('$site${Platform.pathSeparator}index.html').existsSync(),
      'docs writes a site from an OpenAPI file',
      docs,
    );
    final docsMissing = await cli(['docs', '${dir.path}/no-such-file.json']);
    check(
      docsMissing.exitCode == 1,
      'docs on a missing file exits 1',
      docsMissing,
    );
    final docsUsage = await cli(['docs']);
    check(docsUsage.exitCode == 2, 'docs without a file exits 2', docsUsage);

    final usage = await cli(['run', collection, '--bogus']);
    check(usage.exitCode == 2, 'a wrong option exits 2', usage);
    final missing = await cli(['run', '${dir.path}/no-such-file.json']);
    check(missing.exitCode == 2, 'a missing file exits 2', missing);
  } finally {
    await server.close(force: true);
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // A temp folder left behind is not a failure.
    }
  }
  if (exitCode == 0) stdout.writeln('apiworkbench-cli smoke test passed');
}
