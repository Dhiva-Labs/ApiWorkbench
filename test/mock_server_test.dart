import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/mock/mock_server.dart';
import 'package:api_workbench/services/mock/mock_table.dart';
import 'package:flutter_test/flutter_test.dart';

ResponseExample ex(
  String name,
  int status,
  String body, {
  Map<String, String> headers = const {'Content-Type': 'application/json'},
  RequestModel? from,
}) => ResponseExample(
  name: name,
  statusCode: status,
  statusText: '',
  headers: [for (final e in headers.entries) KV(key: e.key, value: e.value)],
  body: body,
  originalRequest: from,
);

RequestModel req(
  String method,
  String url, {
  String name = 'r',
  List<ResponseExample> examples = const [],
  RequestKind kind = RequestKind.http,
}) => RequestModel(
  name: name,
  method: method,
  url: url,
  kind: kind,
  examples: [...examples],
);

CollectionModel shop() => CollectionModel(
  name: 'Shop',
  requests: [
    req(
      'GET',
      '{{baseUrl}}/items',
      name: 'List items',
      examples: [
        ex('All', 200, '[{"id":1},{"id":2}]'),
        ex(
          'Sold',
          200,
          '[{"id":2}]',
          from: RequestModel(
            url: '{{baseUrl}}/items',
            params: [KV(key: 'status', value: 'sold')],
          ),
        ),
        ex('Down', 503, '{"error":"down"}'),
      ],
    ),
    req(
      'GET',
      '{{baseUrl}}/items/:id',
      name: 'Get item',
      examples: [
        ex(
          'Found',
          200,
          r'{"id":"{{$path.id}}","trace":"{{$header.x-trace}}"}',
        ),
        ex('Missing', 404, '{"error":"no such item"}'),
      ],
    ),
    req(
      'GET',
      '{{baseUrl}}/items/special',
      name: 'Special',
      examples: [ex('Special', 200, '{"special":true}')],
    ),
    req(
      'POST',
      'https://api.example.com/v2/items?dry=1',
      name: 'Create',
      examples: [
        ex(
          'Created',
          201,
          r'{"id":"{{$guid}}","name":"{{$body.name}}","first":"{{$body.tags.0}}","page":"{{$query.page}}","env":"{{region}}"}',
          headers: {
            'Content-Type': 'application/json',
            'Content-Encoding': 'gzip',
            'Content-Length': '999',
            'Location': r'/v2/items/{{$body.name}}',
          },
        ),
      ],
    ),
    req(
      'DELETE',
      '{{baseUrl}}/items/:id',
      name: 'Delete',
      examples: [ex('Gone', 204, '', headers: const {})],
    ),
    req('GET', '{{baseUrl}}/nothing', name: 'No example'),
    req(
      'GET',
      'ws://x/socket',
      name: 'Socket',
      kind: RequestKind.websocket,
      examples: [ex('x', 200, '')],
    ),
    req(
      'GET',
      '{{baseUrl}}/tenants/{{tenant}}/plain',
      name: 'Plain',
      examples: [ex('Text', 200, 'hello', headers: const {})],
    ),
  ],
);

void main() {
  group('MockTable', () {
    test('builds routes from examples and says what it left out', () {
      final t = MockTable.compile(shop(), {'region': 'eu'});
      expect(
        [for (final r in t.routes) '${r.method} ${r.pattern}'],
        [
          'GET /items',
          'GET /items/:id',
          'GET /items/special',
          'POST /v2/items',
          'DELETE /items/:id',
          'GET /tenants/:tenant/plain',
        ],
      );
      expect(t.replyCount, 9);
      expect(
        [for (final s in t.skipped) '${s.requestName}: ${s.reason}'],
        [
          'No example: no saved example',
          'Socket: websocket requests are not mocked',
        ],
      );
    });

    test('a literal route wins over a parameter route', () {
      final t = MockTable.compile(shop());
      expect(
        t.match('GET', ['items', 'special'])!.route.requestName,
        'Special',
      );
      final m = t.match('GET', ['items', '42'])!;
      expect(m.route.requestName, 'Get item');
      expect(m.param('id'), '42');
      expect(t.match('GET', ['items', '42', 'x']), isNull);
      expect(t.match('PUT', ['items']), isNull);
      expect(t.methodsFor(['items', '42']), ['GET', 'DELETE']);
    });

    test('a known variable in the path is a literal segment', () {
      final t = MockTable.compile(shop(), {'tenant': 'acme'});
      expect(t.match('GET', ['tenants', 'acme', 'plain']), isNotNull);
      expect(t.match('GET', ['tenants', 'other', 'plain']), isNull);
    });

    test('a base path kept in a variable becomes its segments', () {
      final c = CollectionModel(
        name: 'c',
        requests: [
          req(
            'GET',
            '{{host}}/{{basePath}}/items',
            examples: [ex('ok', 200, '1')],
          ),
        ],
      );
      final t = MockTable.compile(c, {'basePath': 'api/v2'});
      expect(t.routes.single.pattern, '/api/v2/items');
      expect(t.match('GET', ['api', 'v2', 'items']), isNotNull);
      // Without a value the variable matches any one segment.
      final loose = MockTable.compile(c);
      expect(loose.routes.single.pattern, '/:basePath/items');
      expect(loose.match('GET', ['anything', 'items']), isNotNull);
    });

    test('HEAD uses the GET route', () {
      final t = MockTable.compile(shop());
      expect(t.match('HEAD', ['items'])!.route.method, 'GET');
    });

    test('requests with the same method and path share a route', () {
      final c = CollectionModel(
        name: 'c',
        requests: [
          req('get', 'http://h/a/', examples: [ex('one', 200, '1')]),
          req('GET', '{{u}}/a', examples: [ex('two', 500, '2')]),
        ],
      );
      final t = MockTable.compile(c);
      expect(t.routes, hasLength(1));
      expect([for (final r in t.routes.single.replies) r.name], ['one', 'two']);
    });

    test('picks by id, name, code, saved query, then the first 2xx', () {
      final t = MockTable.compile(shop());
      final r = t.match('GET', ['items'])!.route;
      expect(t.pick(r)!.name, 'All');
      expect(t.pick(r, query: {'status': 'sold', 'x': '1'})!.name, 'Sold');
      expect(t.pick(r, query: {'status': 'new'})!.name, 'All');
      expect(t.pick(r, wantCode: 503)!.name, 'Down');
      expect(t.pick(r, wantCode: 418), isNull);
      expect(t.pick(r, wantName: 'sold')!.name, 'Sold');
      expect(t.pick(r, wantName: 'nope'), isNull);
      expect(t.pick(r, wantId: r.replies[2].id)!.name, 'Down');
    });

    test('a route with only error examples answers with the first', () {
      final c = CollectionModel(
        name: 'c',
        requests: [
          req('GET', '/x', examples: [ex('a', 500, ''), ex('b', 404, '')]),
        ],
      );
      final t = MockTable.compile(c);
      expect(t.pick(t.routes.single)!.name, 'a');
    });

    test('keeps encoded bodies only within the budget', () {
      final big = 'x' * (MockTable.cacheBudget - 10);
      final c = CollectionModel(
        name: 'c',
        requests: [
          req('GET', '/a', examples: [ex('a', 200, big)]),
          req('GET', '/b', examples: [ex('b', 200, 'y' * 100)]),
          req('GET', '/c', examples: [ex('c', 200, 'zz')]),
        ],
      );
      final t = MockTable.compile(c);
      final a = t.routes[0].replies.single;
      final b = t.routes[1].replies.single;
      final cc = t.routes[2].replies.single;
      expect(t.staticBody(a).length, big.length);
      expect(a.cached, isTrue);
      expect(t.staticBody(b).length, 100);
      expect(b.cached, isFalse, reason: 'over the budget');
      t.staticBody(cc);
      expect(cc.cached, isTrue);
      expect(t.cachedBytes, lessThanOrEqualTo(MockTable.cacheBudget));
      // The route keeps the collection's string, not a copy.
      expect(identical(a.body, c.requests[0].examples.single.body), isTrue);
    });
  });

  group('MockLog', () {
    test('is a ring that keeps the newest', () {
      final log = MockLog(3);
      MockHit hit(int i) => MockHit(
        at: DateTime(2026),
        method: 'GET',
        path: '/$i',
        status: 200,
        micros: 1,
        bytes: 0,
      );
      for (var i = 0; i < 5; i++) {
        log.add(hit(i));
      }
      expect(log.length, 3);
      expect([for (final h in log.toList()) h.path], ['/4', '/3', '/2']);
      log.clear();
      expect(log.length, 0);
    });
  });

  group('MockServer', () {
    late MockServer server;
    late HttpClient client;

    Future<({int status, String body, HttpHeaders headers})> call(
      String method,
      String path, {
      Map<String, String> headers = const {},
      String? body,
    }) async {
      final r = await client.openUrl(
        method,
        Uri.parse('http://127.0.0.1:${server.port}$path'),
      );
      headers.forEach(r.headers.set);
      if (body != null) r.write(body);
      final res = await r.close();
      final text = await utf8.decodeStream(res);
      return (status: res.statusCode, body: text, headers: res.headers);
    }

    setUp(() async {
      server = await MockServer.start(
        MockTable.compile(shop(), {'region': 'eu'}),
        config: const MockServerConfig(port: 0, logSize: 5),
      );
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await server.stop();
    });

    test('answers with the saved example', () async {
      final r = await call('GET', '/items');
      expect(r.status, 200);
      expect(r.body, '[{"id":1},{"id":2}]');
      expect(r.headers.contentType!.mimeType, 'application/json');
      expect(r.headers.value('x-frame-options'), isNull);
      expect(server.total, 1);
      expect(server.matched, 1);
      expect(server.log[0].route, '/items');
      expect(server.log[0].reply, 'All');
    });

    test('chooses an example by query, code and name', () async {
      expect((await call('GET', '/items?status=sold')).body, '[{"id":2}]');
      final down = await call(
        'GET',
        '/items',
        headers: {'x-mock-response-code': '503'},
      );
      expect(down.status, 503);
      expect(down.body, '{"error":"down"}');
      final missing = await call(
        'GET',
        '/items/7',
        headers: {'x-mock-response-name': 'missing'},
      );
      expect(missing.status, 404);
    });

    test('a code without an example is answered bare', () async {
      final r = await call(
        'GET',
        '/items',
        headers: {'x-mock-response-code': '418'},
      );
      expect(r.status, 418);
      expect(r.body, isEmpty);
    });

    test('fills placeholders from the request', () async {
      final r = await call('GET', '/items/abc', headers: {'x-trace': 't1'});
      expect(jsonDecode(r.body), {'id': 'abc', 'trace': 't1'});

      final made = await call(
        'POST',
        '/v2/items?page=3',
        body: '{"name":"lamp","tags":["new","blue"]}',
      );
      expect(made.status, 201);
      final j = jsonDecode(made.body) as Map;
      expect(j['name'], 'lamp');
      expect(j['first'], 'new');
      expect(j['page'], '3');
      expect(j['env'], 'eu');
      expect((j['id'] as String).length, 36);
      expect(made.headers.value('location'), '/v2/items/lamp');
      // The saved transfer headers are not replayed.
      expect(made.headers.value('content-encoding'), isNull);
      expect(made.headers.contentLength, made.body.length);
    });

    test('204 has no body and HEAD has none either', () async {
      final gone = await call('DELETE', '/items/1');
      expect(gone.status, 204);
      expect(gone.body, isEmpty);
      final head = await call('HEAD', '/items');
      expect(head.status, 200);
      expect(head.body, isEmpty);
      expect(head.headers.contentLength, '[{"id":1},{"id":2}]'.length);
      // The connection is still usable.
      expect((await call('GET', '/items')).status, 200);
    });

    test('guesses a content type when the example has none', () async {
      final r = await call('GET', '/tenants/t1/plain');
      expect(r.body, 'hello');
      expect(r.headers.contentType!.mimeType, 'text/plain');
    });

    test('404 and 405 explain themselves', () async {
      final none = await call('GET', '/unknown');
      expect(none.status, 404);
      expect(jsonDecode(none.body)['error'], contains('/unknown'));
      final wrong = await call('PUT', '/items');
      expect(wrong.status, 405);
      expect(wrong.headers.value('allow'), 'GET');
      expect(server.matched, 0);
      expect(server.log[0].matched, isFalse);
    });

    test('answers CORS preflight and marks answers for browsers', () async {
      final pre = await call(
        'OPTIONS',
        '/items',
        headers: {
          'origin': 'http://localhost:5173',
          'access-control-request-method': 'POST',
          'access-control-request-headers': 'content-type, authorization',
        },
      );
      expect(pre.status, 204);
      expect(
        pre.headers.value('access-control-allow-origin'),
        'http://localhost:5173',
      );
      expect(pre.headers.value('access-control-allow-methods'), 'POST');
      expect(
        pre.headers.value('access-control-allow-headers'),
        'content-type, authorization',
      );
      final plain = await call('GET', '/items');
      expect(plain.headers.value('access-control-allow-origin'), '*');
    });

    test('x-mock-delay waits', () async {
      final sw = Stopwatch()..start();
      await call('GET', '/items', headers: {'x-mock-delay': '120'});
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(110));
      expect(server.log[0].micros, greaterThanOrEqualTo(110000));
    });

    test('the log keeps only the newest requests', () async {
      for (var i = 0; i < 8; i++) {
        await call('GET', '/items/$i');
      }
      expect(server.total, 8);
      expect(server.log.length, 5);
      expect(server.log[0].path, '/items/7');
    });

    test('a large upload is drained without being kept', () async {
      final r = await call('POST', '/v2/items', body: 'x' * (2 * 1024 * 1024));
      expect(r.status, 201);
      // Only the first part of the body is available to placeholders.
      expect(jsonDecode(r.body)['name'], '');
    });

    test('serves the table its source returns', () async {
      await server.stop();
      var table = MockTable.compile(shop());
      server = await MockServer.start(
        table,
        config: const MockServerConfig(port: 0),
        tableSource: () => table,
      );
      expect((await call('GET', '/later')).status, 404);
      table = MockTable.compile(
        CollectionModel(
          name: 'next',
          requests: [
            req('GET', '/later', examples: [ex('ok', 200, 'now')]),
          ],
        ),
      );
      expect((await call('GET', '/later')).body, 'now');
    });
  });

  test(
    'cors off sends no cors headers and treats OPTIONS as a request',
    () async {
      final server = await MockServer.start(
        MockTable.compile(shop()),
        config: const MockServerConfig(port: 0, cors: false),
      );
      final client = HttpClient();
      try {
        final r = await client.openUrl(
          'OPTIONS',
          Uri.parse('http://127.0.0.1:${server.port}/items'),
        );
        r.headers.set('access-control-request-method', 'GET');
        final res = await r.close();
        await res.drain<void>();
        expect(res.statusCode, 405);
        expect(res.headers.value('access-control-allow-origin'), isNull);
      } finally {
        client.close(force: true);
        await server.stop();
      }
    },
  );

  test('a port in use is reported', () async {
    final first = await MockServer.start(
      MockTable.empty(),
      config: const MockServerConfig(port: 0),
    );
    try {
      await expectLater(
        MockServer.start(
          MockTable.empty(),
          config: MockServerConfig(port: first.port),
        ),
        throwsA(isA<SocketException>()),
      );
    } finally {
      await first.stop();
    }
  });
}
