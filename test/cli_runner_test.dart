import 'dart:io';

import 'package:api_workbench/cli/loader.dart';
import 'package:api_workbench/cli/reporter_json.dart';
import 'package:api_workbench/cli/runner.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/cookie_store.dart';
import 'package:api_workbench/services/http_service.dart';
import 'package:api_workbench/services/scripting/script_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// A script engine that answers from a function.
class _FakeEngine implements ScriptEngine {
  _FakeEngine(this.onRun);
  final ScriptOutcome Function(ScriptContext) onRun;

  @override
  Future<ScriptOutcome> run(
    List<ScriptSource> scripts,
    ScriptContext ctx,
  ) async => onRun(ctx);

  @override
  void dispose() {}
}

void main() {
  late HttpServer server;
  late String base;
  late HttpService http;
  final paths = <String>[];

  setUp(() async {
    paths.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      paths.add(req.uri.path);
      req.response
        ..headers.contentType = ContentType.json
        ..write('{"state":"pending"}');
      await req.response.close();
    });
    http = HttpService()
      ..configure(AppSettings())
      ..cookieJar = PersistentCookieJar();
  });

  tearDown(() async {
    http.dispose();
    await server.close(force: true);
  });

  /// "Poll" sends the run back to itself until the state is ready, which
  /// this server never reports; "After" must then never be reached.
  LoadedRun polling() {
    final collection = CollectionModel(
      name: 'Polling',
      requests: [
        RequestModel(name: 'Start', url: '$base/start'),
        RequestModel(name: 'Poll', url: '$base/poll', testScript: 'poll'),
        RequestModel(name: 'After', url: '$base/after'),
      ],
    );
    return LoadedRun(
      collection: collection,
      requests: collection.requests,
      globals: [],
      environment: null,
      environmentName: null,
      data: const [],
    );
  }

  ScriptEngine loopForever() => _FakeEngine(
    (ctx) => ScriptOutcome(next: const NextRequest.named('Poll')),
  );

  test('a setNextRequest loop that never ends fails the run', () async {
    final report = await CliRunner(
      http,
      engine: loopForever(),
      stepLimit: 6,
    ).run(polling(), const RunSettings());

    expect(paths, ['/start', ...List.filled(5, '/poll')]);
    expect(report.passed, isFalse);
    expect(report.exitCode, 1);
    expect(report.steps.length, 7, reason: 'six requests and the stop');
    final stop = report.steps.last;
    expect(stop.name, 'Poll', reason: 'the request that was due next');
    expect(stop.url, '$base/poll');
    expect(stop.pass, isFalse);
    expect(stop.error, contains('after 6 requests'));
    expect(stop.error, contains('setNextRequest'));
    final failure = stop.failures.single;
    expect(failure.type, 'RequestError');

    // Every reporter reads the steps; the JSON one shows the failure.
    final json = reportToJson(report);
    expect(json['passed'], isFalse);
    expect(
      ((json['failures'] as List).single as Map)['message'],
      contains('setNextRequest'),
    );
  });

  test('every iteration that loops is reported, and --bail stops at the '
      'first', () async {
    final all = await CliRunner(
      http,
      engine: loopForever(),
      stepLimit: 3,
    ).run(polling(), const RunSettings(iterationCount: 2));
    expect(all.steps.where((s) => s.error != null).length, 2);
    expect(all.bailed, isFalse);

    final bailed = await CliRunner(
      http,
      engine: loopForever(),
      stepLimit: 3,
    ).run(polling(), const RunSettings(iterationCount: 2, bail: true));
    expect(bailed.steps.where((s) => s.error != null).length, 1);
    expect(bailed.bailed, isTrue);
    expect(bailed.steps.last.iteration, 1);
  });

  test('a run that reaches the end is not touched by the limit', () async {
    // Exactly as many requests as the limit allows, and the list ends.
    var polls = 0;
    final engine = _FakeEngine(
      (ctx) => ScriptOutcome(
        next: ++polls < 4 ? const NextRequest.named('Poll') : null,
      ),
    );
    final report = await CliRunner(
      http,
      engine: engine,
      stepLimit: 6,
    ).run(polling(), const RunSettings());
    expect(paths, ['/start', '/poll', '/poll', '/poll', '/poll', '/after']);
    expect(report.passed, isTrue);
    expect(report.steps.length, 6);
    expect(CliRunner.maxStepsPerPass, 10000);
  });
}
