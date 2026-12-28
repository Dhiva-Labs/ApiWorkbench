import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/curl.dart';
import 'package:api_workbench/services/doc_export.dart';
import 'package:api_workbench/services/runner.dart';
import 'package:api_workbench/services/workspace.dart';

void main() {
  group('workspace export/import', () {
    test('round trip preserves collections and environments', () {
      final col = CollectionModel(
        name: 'API',
        requests: [RequestModel(name: 'r1', url: 'https://x', method: 'POST')],
      );
      final env = EnvironmentModel(
        name: 'Dev',
        variables: [KV(key: 'base', value: 'https://x')],
      );
      final json = buildWorkspaceJson([col], [env]);
      final ws = parseWorkspaceJson(json);
      expect(ws.collections.single.name, 'API');
      expect(ws.collections.single.requests.single.method, 'POST');
      expect(ws.environments.single.variables.single.key, 'base');
      // Ids survive so re-imports replace instead of duplicating.
      expect(ws.collections.single.id, col.id);
    });

    test('rejects non-workspace files with a readable error', () {
      expect(
        () => parseWorkspaceJson('{"foo": 1}'),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => parseWorkspaceJson('not json'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('markdown doc export', () {
    test('contains request line, response body, and masks secrets', () {
      final r = RequestModel(
        name: 'Login',
        method: 'POST',
        url: 'https://api.x.dev/login',
        authType: AuthType.bearer,
        bearerToken: 'super-secret-token',
        headers: [KV(key: 'X-Api-Key', value: 'also-secret')],
        bodyType: BodyType.json,
        body: '{"user":"a"}',
      );
      final res = ResponseData(
        statusCode: 200,
        statusMessage: 'OK',
        headers: const {
          'content-type': ['application/json'],
        },
        bodyBytes: utf8.encode('{"token":"xyz"}'),
        durationMs: 88,
      );
      final md = buildMarkdownDoc(r, res);
      expect(md, contains('# Login'));
      expect(md, contains('**POST** `https://api.x.dev/login`'));
      expect(md, contains('`200 OK`'));
      expect(md, contains('"token": "xyz"'));
      expect(md, isNot(contains('super-secret-token')));
      expect(md, isNot(contains('also-secret')));
      expect(md, contains('••••••'));
    });

    test('masks cookies, token headers and credential parameters', () {
      final r = RequestModel(
        name: 'Session',
        method: 'POST',
        url: 'https://api.x.dev/me?api_key=query-key-123&page=2',
        params: [
          KV(key: 'access_token', value: 'param-token-456'),
          KV(key: 'limit', value: '10'),
        ],
        headers: [
          KV(key: 'Cookie', value: 'sid=cookie-value-789'),
          KV(key: 'X-Auth-Token', value: 'header-token-012'),
          KV(key: 'Accept', value: 'application/json'),
        ],
        bodyType: BodyType.formUrlEncoded,
        formFields: [
          KV(key: 'password', value: 'form-password-345'),
          KV(key: 'user', value: 'ada'),
        ],
      );
      final res = ResponseData(
        statusCode: 200,
        statusMessage: 'OK',
        headers: const {
          'set-cookie': ['sid=new-cookie-678; Path=/; HttpOnly'],
          'x-auth-token': ['response-token-901'],
          'content-type': ['text/plain'],
        },
        bodyBytes: utf8.encode('ok'),
      );
      final md = buildMarkdownDoc(r, res);
      for (final leak in [
        'query-key-123',
        'param-token-456',
        'cookie-value-789',
        'header-token-012',
        'form-password-345',
        'new-cookie-678',
        'response-token-901',
      ]) {
        expect(md, isNot(contains(leak)), reason: leak);
      }
      // What is not a credential stays, in the tables and in the cURL block.
      expect(md, contains('page=2'));
      expect(md, contains('| limit | 10 |'));
      expect(md, contains('| Accept | application/json |'));
      expect(md, contains('| user | ada |'));
      expect(md, contains('| content-type | text/plain |'));
      expect(md, contains("-H 'Accept: application/json'"));
      expect(md, contains("--data-urlencode 'user=ada'"));
    });

    test('a body or header with backticks or HTML stays text', () {
      const evil = 'x\n```\n<img src=x onerror=alert(1)>\n# not a heading';
      final r = RequestModel(
        name: 'Evil <b>name</b>',
        method: 'POST',
        url: 'https://api.x.dev/a`b',
        headers: [KV(key: 'X-Note', value: 'a|b <script>alert(1)</script>')],
        bodyType: BodyType.text,
        body: evil,
      );
      final res = ResponseData(
        statusCode: 200,
        statusMessage: 'OK` <i>x</i>',
        headers: const {
          'x-html': ['<img src=x onerror=alert(2)> | `tick`'],
        },
        bodyBytes: utf8.encode(evil),
      );
      final md = buildMarkdownDoc(r, res);

      // Outside the fenced blocks and the inline code spans no line holds
      // a tag, and every fence is closed by one of its own length.
      final span = RegExp(r'(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)');
      String? fence;
      for (final line in md.split('\n')) {
        final run = RegExp(r'^(`{3,})').firstMatch(line)?.group(1);
        if (fence == null) {
          if (run != null) {
            fence = run;
          } else {
            expect(
              line.replaceAll(span, ''),
              isNot(contains(RegExp(r'(?<!\\)<[A-Za-z/]'))),
              reason: 'live HTML outside a code block: $line',
            );
          }
        } else if (line == fence) {
          fence = null;
        }
      }
      expect(fence, isNull, reason: 'a code block was left open');

      // Both bodies sit in a fence longer than the one they contain.
      expect(RegExp('````text\n|````\n').allMatches(md).length, greaterThan(1));
      expect(md, contains('````\n$evil\n````'));
      expect(md, contains(r'# Evil \<b\>name\</b\>'));
      expect(md, contains(r'a\|b \<script\>'));
      expect(md, contains('**POST** ``https://api.x.dev/a`b``'));
      expect(md, contains('``200 OK` <i>x</i>``'));
      expect(md, contains(r'\<img src=x onerror=alert(2)\> \| \`tick\`'));
    });
  });

  group('data rows parsing', () {
    test('valid JSON array of objects', () {
      final rows = parseDataRows('[{"id": 1, "name": "a"}, {"id": 2}]');
      expect(rows, hasLength(2));
      expect(rows![0]['id'], '1');
      expect(rows[0]['name'], 'a');
    });

    test('invalid inputs return null', () {
      expect(parseDataRows(''), isNull);
      expect(parseDataRows('{"id":1}'), isNull);
      expect(parseDataRows('[1,2]'), isNull);
      expect(parseDataRows('nope'), isNull);
    });
  });

  group('graphql', () {
    test('curl export wraps query and variables in JSON envelope', () {
      final r = RequestModel(
        method: 'POST',
        url: 'https://x/graphql',
        bodyType: BodyType.graphql,
        body: 'query { users { id } }',
        graphqlVariables: '{"limit": 5}',
      );
      final cmd = toCurl(r);
      expect(cmd, contains('"query":"query { users { id } }"'));
      expect(cmd, contains('"variables":{"limit":5}'));
    });

    test('graphql fields survive JSON round trip', () {
      final r = RequestModel(
        bodyType: BodyType.graphql,
        body: 'query {}',
        graphqlVariables: '{"a":1}',
      );
      final back = RequestModel.fromJson(r.toJson());
      expect(back.bodyType, BodyType.graphql);
      expect(back.graphqlVariables, '{"a":1}');
    });
  });

  group('settings', () {
    test('settings JSON round trip', () {
      final s = AppSettings(
        verifySsl: false,
        connectTimeoutS: 10,
        receiveTimeoutS: 20,
      );
      final back = AppSettings.fromJson(s.toJson());
      expect(back.verifySsl, isFalse);
      expect(back.connectTimeoutS, 10);
      expect(back.receiveTimeoutS, 20);
    });
  });
}
