import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/http_service.dart';
import 'package:api_workbench/services/load_report.dart';
import 'package:api_workbench/services/load_test.dart';
import 'package:flutter_test/flutter_test.dart';

String _fx(String name) =>
    '${Directory.current.path}/test/fixtures/certs/$name';

/// What a server saw of one request, without the parts that differ by
/// nature between two sends (the connection's own headers).
String _seen(HttpRequest req, String body) {
  final headers = <String, String>{};
  req.headers.forEach((name, values) {
    if (const {'host', 'connection', 'accept-encoding'}.contains(name)) return;
    headers[name] = values.join(', ');
  });
  return jsonEncode({
    'method': req.method,
    'uri': req.requestedUri.toString(),
    'headers': Map.fromEntries(
      headers.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    ),
    'body': body,
    'cert': req.certificate?.subject,
  });
}

/// A server that keeps what it saw of every request.
Future<(HttpServer, List<String>)> _recorder({bool tls = false}) async {
  final server = tls
      ? await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          SecurityContext()
            ..useCertificateChain(_fx('server.pem'))
            ..usePrivateKey(_fx('server.key'))
            ..setTrustedCertificates(_fx('ca.pem')),
          requestClientCertificate: true,
        )
      : await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final seen = <String>[];
  server.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    seen.add(_seen(req, body));
    req.response
      ..headers.contentType = ContentType.json
      ..write('{"ok":true}');
    await req.response.close();
  });
  addTearDown(() => server.close(force: true));
  return (server, seen);
}

/// Sends [request] once as the editor does and once through a load test
/// on a background thread, and returns what the server saw of each.
Future<(String, String)> _bothWays(
  RequestModel request,
  List<String> seen, {
  AppSettings? settings,
  Map<String, String> vars = const {},
  AuthConfig? inherited,
}) async {
  settings ??= AppSettings();
  final http = HttpService()..configure(settings);
  addTearDown(http.dispose);
  final direct = await http.send(
    request,
    // A load test adds these two for every user; the editor has neither.
    {...vars, 'vu': '1', 'iteration': '1'},
    tabId: 't',
    auth: inherited,
    record: false,
  );
  expect(direct.error, isNull);
  expect(seen, hasLength(1));

  final svc = LoadTestService(settings);
  addTearDown(svc.dispose);
  await svc.start(
    plan: [LoadStep(request, auth: inherited)],
    config: LoadTestConfig(virtualUsers: 1, iterations: 1),
    vars: vars,
  );
  expect(svc.ranInBackground, isTrue);
  expect(svc.error, isNull);
  expect(svc.failed, 0, reason: svc.steps.first.errors.toString());
  expect(seen, hasLength(2));
  return (seen[0], seen[1]);
}

void main() {
  group('a load test request arrives like a normal send', () {
    test('variables, headers, query and a JSON body', () async {
      final (server, seen) = await _recorder();
      final (a, b) = await _bothWays(
        RequestModel(
          method: 'POST',
          url: '{{base}}/orders/{{orderId}}?page={{page}}',
          params: [KV(key: 'sort', value: '{{sort}}')],
          headers: [
            KV(key: 'X-Tenant', value: '{{tenant}}'),
            KV(key: 'Accept', value: 'application/json'),
          ],
          bodyType: BodyType.json,
          body: '{"name":"{{name}}","user":{{vu}}}',
        ),
        seen,
        vars: {
          'base': 'http://127.0.0.1:${server.port}',
          'orderId': '42',
          'page': '3',
          'sort': 'desc',
          'tenant': 'acme',
          'name': 'Lamp',
        },
      );
      expect(b, a);
      expect(a, contains('/orders/42?page=3&sort=desc'));
      expect(a, contains('"x-tenant":"acme"'));
      expect(jsonDecode(a)['body'], '{"name":"Lamp","user":1}');
    });

    for (final (name, auth, expected) in [
      (
        'basic',
        AuthConfig(
          type: AuthType.basic,
          basicUser: '{{user}}',
          basicPassword: '{{pass}}',
        ),
        'Basic ${base64Encode(utf8.encode('ada:s3cret'))}',
      ),
      (
        'bearer',
        AuthConfig(type: AuthType.bearer, bearerToken: '{{token}}'),
        'Bearer tok-123',
      ),
    ]) {
      test('$name auth', () async {
        final (server, seen) = await _recorder();
        final (a, b) = await _bothWays(
          RequestModel(url: 'http://127.0.0.1:${server.port}/me', auth: auth),
          seen,
          vars: {'user': 'ada', 'pass': 's3cret', 'token': 'tok-123'},
        );
        expect(b, a);
        expect(jsonDecode(a)['headers']['authorization'], expected);
      });
    }

    test('an API key in the query and one in a header', () async {
      final (server, seen) = await _recorder();
      for (final inHeader in [true, false]) {
        seen.clear();
        final (a, b) = await _bothWays(
          RequestModel(
            url: 'http://127.0.0.1:${server.port}/items',
            auth: AuthConfig(
              type: AuthType.apiKey,
              apiKeyName: 'X-Key',
              apiKeyValue: '{{key}}',
              apiKeyInHeader: inHeader,
            ),
          ),
          seen,
          vars: {'key': 'k-9'},
        );
        expect(b, a);
        expect(a, contains(inHeader ? '"x-key":"k-9"' : 'X-Key=k-9'));
      }
    });

    test('auth inherited from the folder or collection', () async {
      final (server, seen) = await _recorder();
      final (a, b) = await _bothWays(
        RequestModel(
          url: 'http://127.0.0.1:${server.port}/me',
          auth: AuthConfig(type: AuthType.inherit),
        ),
        seen,
        inherited: AuthConfig(
          type: AuthType.bearer,
          bearerToken: 'from-folder',
        ),
      );
      expect(b, a);
      expect(jsonDecode(a)['headers']['authorization'], 'Bearer from-folder');
    });

    test('a custom proxy receives both, with its credentials', () async {
      // The "proxy" answers by itself: what matters is that both sends
      // go to it, for the same target and with the same proxy login.
      final (proxy, seen) = await _recorder();
      final settings = AppSettings()
        ..network = NetworkSettings(
          proxyMode: ProxyMode.custom,
          proxyHost: '127.0.0.1',
          proxyPort: proxy.port,
          proxyUser: 'pu',
          proxyPassword: 'pp',
          proxyBypass: '',
        );
      final (a, b) = await _bothWays(
        RequestModel(url: 'http://upstream.test/v1/things?x=1'),
        seen,
        settings: settings,
      );
      expect(b, a);
      expect(a, contains('http://upstream.test/v1/things?x=1'));
      expect(
        jsonDecode(a)['headers']['proxy-authorization'],
        'Basic ${base64Encode(utf8.encode('pu:pp'))}',
      );
    });

    test('a client certificate and an own CA over TLS', () async {
      final (server, seen) = await _recorder(tls: true);
      final settings = AppSettings()
        ..network = NetworkSettings(
          proxyMode: ProxyMode.none,
          caCertPath: _fx('ca.pem'),
          clientCerts: [
            ClientCertificate(
              host: '127.0.0.1',
              certPath: _fx('client.pem'),
              keyPath: _fx('client.key'),
            ),
          ],
        );
      final (a, b) = await _bothWays(
        RequestModel(url: 'https://127.0.0.1:${server.port}/secure'),
        seen,
        settings: settings,
      );
      expect(b, a);
      expect(jsonDecode(a)['cert'], isNotNull, reason: 'certificate presented');
    });

    test('TLS verification switched off', () async {
      final (server, seen) = await _recorder(tls: true);
      final (a, b) = await _bothWays(
        RequestModel(url: 'https://127.0.0.1:${server.port}/plain'),
        seen,
        settings: AppSettings()
          ..verifySsl = false
          ..network = NetworkSettings(proxyMode: ProxyMode.none),
      );
      expect(b, a);
    });

    test('an untrusted server fails in both, with the same reason', () async {
      final (server, seen) = await _recorder(tls: true);
      final settings = AppSettings()
        ..network = NetworkSettings(proxyMode: ProxyMode.none);
      final request = RequestModel(
        url: 'https://127.0.0.1:${server.port}/plain',
      );
      final http = HttpService()..configure(settings);
      addTearDown(http.dispose);
      final direct = await http.send(request, const {}, tabId: 't');
      expect(direct.error, isNotNull);

      final svc = LoadTestService(settings);
      addTearDown(svc.dispose);
      await svc.start(
        plan: [LoadStep(request)],
        config: LoadTestConfig(virtualUsers: 1, iterations: 1),
        vars: const {},
      );
      expect(svc.failed, 1);
      expect(
        svc.steps.single.errors.keys.single,
        contains(direct.error!.split('\n').first.substring(0, 20)),
      );
      expect(seen, isEmpty);
    });
  });

  group('several background threads', () {
    late HttpServer server;
    late List<String> seen;
    setUp(() async => (server, seen) = await _recorder());

    test('share the users and report as one run', () async {
      final svc = LoadTestService(AppSettings());
      const users = 120;
      await svc.start(
        plan: [
          LoadStep(
            RequestModel(url: 'http://127.0.0.1:${server.port}/a?u={{vu}}'),
          ),
          LoadStep(RequestModel(url: 'http://127.0.0.1:${server.port}/b')),
        ],
        config: LoadTestConfig(
          virtualUsers: users,
          iterations: 2,
          bodies: BodyCapture.all,
        ),
        vars: const {},
      );
      expect(svc.ranInBackground, isTrue);
      expect(svc.threads, LoadTestService.threadsFor(users));
      expect(svc.running, isFalse);
      expect(svc.threadsLeft, 0, reason: 'no thread outlives the run');
      expect(svc.error, isNull);
      expect(svc.total.count, users * 2 * 2);
      expect(svc.passed, users * 2 * 2);
      expect(svc.iterationsDone, users * 2);
      expect(svc.steps.map((s) => s.count), [users * 2, users * 2]);
      expect(svc.steps.first.statusCounts, {200: users * 2});
      expect(svc.perSecond.fold<int>(0, (a, b) => a + b), users * 2 * 2);
      expect(seen, hasLength(users * 2 * 2));

      final log = svc.log!;
      expect(log.count, users * 2 * 2);
      expect(log.files, hasLength(svc.threads));
      expect(log.recent, hasLength(LoadLog.recentLimit));
      final entries = await log.entries().toList();
      expect(entries, hasLength(users * 2 * 2));
      expect(entries.map((e) => e.seq).toSet(), hasLength(users * 2 * 2));
      expect(
        entries.map((e) => e.vu).toSet(),
        {for (var u = 1; u <= users; u++) u},
        reason: 'every user ran exactly once, on some thread',
      );
      for (var i = 1; i < entries.length; i++) {
        expect(
          entries[i].offsetMs,
          greaterThanOrEqualTo(entries[i - 1].offsetMs),
          reason: 'the threads\' files read as one log, in time order',
        );
      }
      final csv = await buildLoadCsv(svc);
      expect(csv.trim().split('\r\n'), hasLength(users * 2 * 2 + 1));

      final files = log.files;
      svc.dispose();
      for (var i = 0; i < 100 && files.any((f) => f.existsSync()); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(files.any((f) => f.existsSync()), isFalse);
    });

    test('Stop ends a run that would go on for ever', () async {
      final svc = LoadTestService(AppSettings());
      addTearDown(svc.dispose);
      final run = svc.start(
        plan: [
          LoadStep(RequestModel(url: 'http://127.0.0.1:${server.port}/a')),
        ],
        config: LoadTestConfig(virtualUsers: 150, untilStopped: true),
        vars: const {},
      );
      while (svc.total.count < 300) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(svc.running, isTrue);
      svc.stop();
      expect(svc.stopping, isTrue);
      await run.timeout(const Duration(seconds: 10));
      expect(svc.running, isFalse);
      expect(svc.error, isNull);
      expect(svc.failed, 0, reason: 'cancelled calls are not failures');
      expect(svc.threadsLeft, 0);
      expect(await svc.log!.entries().length, svc.log!.count);
    });

    test('closing the screen mid-run removes the log', () async {
      final dir = Directory.systemTemp.createTempSync('aw-load-bg');
      addTearDown(() => dir.deleteSync(recursive: true));
      final svc = LoadTestService(AppSettings(), logDir: dir);
      final run = svc.start(
        plan: [
          LoadStep(RequestModel(url: 'http://127.0.0.1:${server.port}/a')),
        ],
        config: LoadTestConfig(virtualUsers: 60, untilStopped: true),
        vars: const {},
      );
      while (svc.total.count < 100) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      svc.dispose();
      await run.timeout(const Duration(seconds: 10));
      // The file goes once the threads have ended and closed it; on a busy
      // machine that takes a moment.
      for (var i = 0; i < 100 && dir.listSync().isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(dir.listSync(), isEmpty);
    });

    test('secrets are masked in every thread\'s log file', () async {
      final svc = LoadTestService(AppSettings());
      addTearDown(svc.dispose);
      await svc.start(
        plan: [
          LoadStep(
            RequestModel(
              url: 'http://127.0.0.1:${server.port}/a?key={{apiKey}}',
              auth: AuthConfig(type: AuthType.bearer, bearerToken: '{{token}}'),
            ),
          ),
        ],
        config: LoadTestConfig(
          virtualUsers: 120,
          iterations: 1,
          bodies: BodyCapture.all,
        ),
        vars: const {'apiKey': 'k-SECRET-1', 'token': 't-SECRET-2'},
        secrets: const {'k-SECRET-1', 't-SECRET-2'},
      );
      expect(svc.total.count, 120);
      expect(svc.log!.files.length, greaterThan(1));
      for (final f in svc.log!.files) {
        final text = f.readAsStringSync();
        expect(text, isNotEmpty);
        expect(text, isNot(contains('SECRET')));
      }
      expect(await buildLoadCsv(svc), isNot(contains('SECRET')));
      expect(await buildLoadHtml(svc, 'x'), isNot(contains('SECRET')));
      // The server did get the real values.
      expect(seen.first, contains('k-SECRET-1'));
    });

    test('the main thread is used when asked, with the same totals', () async {
      final svc = LoadTestService(AppSettings(), background: false);
      addTearDown(svc.dispose);
      await svc.start(
        plan: [
          LoadStep(RequestModel(url: 'http://127.0.0.1:${server.port}/a')),
        ],
        config: LoadTestConfig(virtualUsers: 60, iterations: 2),
        vars: const {},
      );
      expect(svc.ranInBackground, isFalse);
      expect(svc.total.count, 120);
      expect(svc.log!.files, hasLength(1));
    });

    test(
      'a computer that cannot keep up is reported, a calm one is not',
      () async {
        Future<double> run({required bool busy}) async {
          final svc = LoadTestService(AppSettings(), background: false);
          addTearDown(svc.dispose);
          // Holding this thread for 30 ms at a time stands in for a
          // processor that is too slow for the load.
          final hog = busy
              ? Timer.periodic(const Duration(milliseconds: 5), (_) {
                  final sw = Stopwatch()..start();
                  while (sw.elapsedMilliseconds < 30) {}
                })
              : null;
          await svc.start(
            plan: [
              LoadStep(RequestModel(url: 'http://127.0.0.1:${server.port}/a')),
            ],
            config: LoadTestConfig(
              virtualUsers: 2,
              durationSec: 1,
              recordLog: false,
            ),
            vars: const {},
          );
          hog?.cancel();
          return svc.clientDelayMs;
        }

        // A shared test machine is never quite calm, so the two runs are
        // compared with each other, not only with the limit.
        final calm = await run(busy: false);
        final busy = await run(busy: true);
        expect(busy, greaterThan(LoadTestService.clientLimitMs));
        expect(busy, greaterThan(calm * 2));
      },
    );

    test('one thread per 50 users, four at most', () {
      expect(LoadTestService.threadsFor(1), 1);
      expect(LoadTestService.threadsFor(50), 1);
      expect(LoadTestService.threadsFor(1000), lessThanOrEqualTo(4));
      expect(
        LoadTestService.threadsFor(1000),
        lessThanOrEqualTo((Platform.numberOfProcessors ~/ 2).clamp(1, 4)),
      );
    });
  });
}
