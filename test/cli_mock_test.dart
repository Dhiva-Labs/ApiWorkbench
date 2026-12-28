import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/cli/cli.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _collection = '''
{
  "info": {
    "name": "Shop",
    "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"
  },
  "variable": [{"key": "region", "value": "eu"}],
  "item": [
    {
      "name": "List items",
      "request": {"method": "GET", "url": "{{baseUrl}}/items"},
      "response": [
        {
          "name": "All",
          "code": 200,
          "status": "OK",
          "header": [{"key": "Content-Type", "value": "application/json"}],
          "body": "[{\\"id\\":1,\\"region\\":\\"{{region}}\\"}]"
        },
        {"name": "Down", "code": 503, "status": "Service Unavailable", "body": "down"}
      ]
    },
    {
      "name": "Get item",
      "request": {"method": "GET", "url": "{{baseUrl}}/items/:id"},
      "response": [
        {
          "name": "Found",
          "code": 200,
          "header": [{"key": "Content-Type", "value": "application/json"}],
          "body": "{\\"id\\":\\"{{\$path.id}}\\"}"
        }
      ]
    },
    {"name": "No example", "request": {"method": "GET", "url": "{{baseUrl}}/none"}}
  ]
}
''';

const _spec = '''
openapi: 3.0.3
info: {title: Pets, version: "1"}
paths:
  /pets:
    get:
      responses:
        "200":
          description: ok
          content:
            application/json:
              schema:
                type: array
                items: {\$ref: "#/components/schemas/Pet"}
    post:
      responses:
        "201":
          description: made
          content:
            application/json:
              example: {id: 7, name: Rex}
  /pets/{petId}:
    get:
      parameters:
        - {name: petId, in: path, required: true, schema: {type: integer}}
      responses:
        "200":
          description: ok
          content:
            application/json:
              schema: {\$ref: "#/components/schemas/Pet"}
        "404": {description: missing}
    delete:
      parameters:
        - {name: petId, in: path, required: true, schema: {type: integer}}
      responses:
        "204": {description: gone}
components:
  schemas:
    Pet:
      type: object
      required: [id, name]
      properties:
        id: {type: integer, example: 3}
        name: {type: string, example: Milo}
        secret: {type: string, writeOnly: true}
''';

void main() {
  late Directory dir;
  late HttpClient client;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('aw_cli_mock');
    client = HttpClient();
  });
  tearDown(() {
    client.close(force: true);
    dir.deleteSync(recursive: true);
  });

  String file(String name, String text) =>
      (File(p.join(dir.path, name))..writeAsStringSync(text)).path;

  Future<({int status, String body})> get(
    int port,
    String path, {
    String method = 'GET',
    Map<String, String> headers = const {},
  }) async {
    final r = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    headers.forEach(r.headers.set);
    final res = await r.close();
    return (status: res.statusCode, body: await utf8.decodeStream(res));
  }

  /// Starts `mock` with [args] on a free port; [use] gets the port and runs
  /// while the server is up.
  Future<({int code, String out, String err})> mock(
    List<String> args, [
    Future<void> Function(int port)? use,
  ]) async {
    final out = _Lines();
    final err = StringBuffer();
    final stop = Completer<void>();
    final run = runCli(
      ['mock', ...args, '--port', '0'],
      out: out,
      err: err,
      stop: stop.future,
    );
    if (use != null) {
      final port = await Future.any([
        out.port,
        run.then((_) => -1),
      ]).timeout(const Duration(seconds: 20));
      if (port > 0) await use(port);
    }
    stop.complete();
    final code = await run.timeout(const Duration(seconds: 20));
    return (code: code, out: '$out', err: '$err');
  }

  test('help describes mock', () async {
    final out = StringBuffer();
    expect(await runCli(['mock', '--help'], out: out), 0);
    expect('$out', contains('apiworkbench-cli mock <file>'));
    expect('$out', contains('x-mock-response-code'));
    final top = StringBuffer();
    await runCli(['--help'], out: top);
    expect('$top', contains('mock   Serve a collection'));
  });

  test('wrong arguments are usage errors', () async {
    final err = StringBuffer();
    expect(await runCli(['mock'], err: err), 2);
    expect('$err', contains('Missing the file to mock'));
    final err2 = StringBuffer();
    expect(await runCli(['mock', 'a.json', '--port', '70000'], err: err2), 2);
    expect('$err2', contains('--port needs a whole number from 0 to 65535'));
  });

  test('serves a Postman collection and prints each request', () async {
    final path = file('shop.json', _collection);
    final r = await mock([path], (port) async {
      final all = await get(port, '/items');
      expect(all.status, 200);
      expect(jsonDecode(all.body), [
        {'id': 1, 'region': 'eu'},
      ]);
      expect((await get(port, '/items/42')).body, '{"id":"42"}');
      final down = await get(
        port,
        '/items',
        headers: {'x-mock-response-code': '503'},
      );
      expect(down.status, 503);
      expect((await get(port, '/none')).status, 404);
    });
    expect(r.code, 0);
    expect(r.out, contains('Mock server for "Shop": 2 routes, 3 examples'));
    expect(r.out, contains('GET     /items  (2 examples)'));
    expect(r.out, contains('GET     /items/:id'));
    expect(r.out, contains('Left out: 1 without a saved example.'));
    expect(r.out, contains('(this machine only)'));
    expect(r.out, contains('GET /items/42 -> 200 "Found"'));
    expect(r.out, contains('GET /none -> 404'));
    expect(r.out, contains('Stopped after 4 requests.'));
  });

  test('--env-var fills placeholders and --quiet prints no requests', () async {
    final path = file('shop.json', _collection);
    final r = await mock([path, '--env-var', 'region=us', '-q'], (port) async {
      expect(jsonDecode((await get(port, '/items')).body), [
        {'id': 1, 'region': 'us'},
      ]);
    });
    expect(r.out, isNot(contains('GET /items ->')));
  });

  test('an OpenAPI file answers from examples and schema samples', () async {
    final path = file('pets.yaml', _spec);
    final r = await mock([path], (port) async {
      final list = await get(port, '/pets');
      expect(list.status, 200);
      expect(jsonDecode(list.body), [
        {'id': 3, 'name': 'Milo'},
      ]);
      final made = await get(port, '/pets', method: 'POST');
      expect(made.status, 201);
      expect(jsonDecode(made.body), {'id': 7, 'name': 'Rex'});
      expect(jsonDecode((await get(port, '/pets/9')).body), {
        'id': 3,
        'name': 'Milo',
      });
      final missing = await get(
        port,
        '/pets/9',
        headers: {'x-mock-response-code': '404'},
      );
      expect(missing.status, 404);
      expect(missing.body, isEmpty);
      expect((await get(port, '/pets/9', method: 'DELETE')).status, 204);
    });
    expect(r.code, 0);
    expect(r.out, contains('4 routes'));
  });

  test('an OpenAPI document split across files is read whole', () async {
    Directory(p.join(dir.path, 'paths')).createSync();
    file(p.join('paths', 'toys.yaml'), '''
get:
  responses:
    "200":
      description: ok
      content:
        application/json:
          example: [{id: 1, name: Ball}]
''');
    final path = file('root.yaml', '''
openapi: 3.0.3
info: {title: Toys, version: "1"}
paths:
  /toys:
    \$ref: ./paths/toys.yaml
''');
    final r = await mock([path], (port) async {
      final toys = await get(port, '/toys');
      expect(toys.status, 200);
      expect(jsonDecode(toys.body), [
        {'id': 1, 'name': 'Ball'},
      ]);
    });
    expect(r.code, 0);
    expect(r.out, contains('GET     /toys'));
  });

  test('a file with nothing to serve exits 1', () async {
    final path = file(
      'empty.json',
      jsonEncode({
        'info': {
          'name': 'Empty',
          'schema':
              'https://schema.getpostman.com/json/collection/v2.1.0/collection.json',
        },
        'item': [
          {
            'name': 'a',
            'request': {'method': 'GET', 'url': 'http://x/a'},
          },
        ],
      }),
    );
    final r = await mock([path]);
    expect(r.code, 1);
    expect(r.err, contains('has nothing to serve'));
  });

  test('a missing file exits 1', () async {
    final r = await mock([p.join(dir.path, 'nope.json')]);
    expect(r.code, 1);
    expect(r.err, contains('Cannot read'));
  });

  test('a port in use exits 1 and says so', () async {
    final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final err = StringBuffer();
      final code = await runCli(
        ['mock', file('shop.json', _collection), '--port', '${taken.port}'],
        out: StringBuffer(),
        err: err,
        stop: Future.value(),
      );
      expect(code, 1);
      expect('$err', contains('Cannot listen on port ${taken.port}'));
    } finally {
      await taken.close();
    }
  });
}

/// Collects what the command prints and finds the port in "Listening on".
class _Lines implements StringSink {
  final _text = StringBuffer();
  final _port = Completer<int>();
  Future<int> get port => _port.future;

  void _scan() {
    if (_port.isCompleted) return;
    final m = RegExp(
      r'Listening on http://localhost:(\d+)',
    ).firstMatch('$_text');
    if (m != null) _port.complete(int.parse(m.group(1)!));
  }

  @override
  void write(Object? object) {
    _text.write(object);
    _scan();
  }

  @override
  void writeln([Object? object = '']) {
    _text.writeln(object);
    _scan();
  }

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) {
    _text.writeAll(objects, separator);
    _scan();
  }

  @override
  void writeCharCode(int charCode) => _text.writeCharCode(charCode);

  @override
  String toString() => '$_text';
}
