import 'package:flutter_test/flutter_test.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/curl.dart';
import 'package:api_workbench/services/http_service.dart';

void main() {
  test('variable substitution replaces known vars and keeps unknown ones', () {
    final vars = {'base': 'https://api.dev', 'id': '42'};
    expect(
      substituteVars('{{base}}/users/{{id}}/{{nope}}', vars),
      'https://api.dev/users/42/{{nope}}',
    );
  });

  test('cURL import parses method, headers, data and url', () {
    final r = fromCurl(
      "curl -X POST 'https://api.example.com/login' -H 'Content-Type: application/json' -d '{\"user\":\"a\"}'",
    );
    expect(r, isNotNull);
    expect(r!.method, 'POST');
    expect(r.url, 'https://api.example.com/login');
    expect(r.headers.single.key, 'Content-Type');
    expect(r.bodyType, BodyType.json);
    expect(r.body, '{"user":"a"}');
  });

  test('cURL import reads a command copied from a browser', () {
    final r = fromCurl(r"""curl 'https://api.example.com/notes?x=1' \
  -H 'accept: application/json' \
  -H 'content-type: application/json' \
  -b 'sid=abc123; theme=dark' \
  --data-raw $'{"title":"it\'s here","text":"a\\nb","mark":"\u0021"}'""");
    expect(r, isNotNull);
    expect(r!.url, 'https://api.example.com/notes?x=1');
    expect(r.method, 'POST');
    expect(r.bodyType, BodyType.json);
    // The $ is the quoting, not the body, and \' does not end the body.
    expect(r.body, r'''{"title":"it's here","text":"a\nb","mark":"!"}''');
    expect(r.headers.map((h) => '${h.key}: ${h.value}'), [
      'accept: application/json',
      'content-type: application/json',
      'Cookie: sid=abc123; theme=dark',
    ]);
  });

  test('cURL import does not take an option value for the URL', () {
    final r = fromCurl(
      "curl --max-time 30 -o out.json -A 'agent/1.0' -b cookies.txt "
      'https://api.example.com/a',
    );
    expect(r!.url, 'https://api.example.com/a');
    expect(r.method, 'GET');
    expect(r.headers.single.key, 'User-Agent');
    expect(r.headers.single.value, 'agent/1.0');
  });

  test('cURL round trip keeps url and bearer auth', () {
    final r = RequestModel(
      method: 'GET',
      url: 'https://api.example.com/me',
      authType: AuthType.bearer,
      bearerToken: 'tok123',
    );
    final cmd = toCurl(r);
    expect(cmd, contains("'https://api.example.com/me'"));
    expect(cmd, contains('Authorization: Bearer tok123'));
  });

  test('request JSON round trip preserves fields', () {
    final r = RequestModel(
      name: 'Create user',
      method: 'POST',
      url: 'https://x.dev/u',
      params: [KV(key: 'a', value: '1')],
      bodyType: BodyType.json,
      body: '{}',
    );
    final back = RequestModel.fromJson(r.toJson());
    expect(back.name, r.name);
    expect(back.method, 'POST');
    expect(back.params.single.key, 'a');
    expect(back.bodyType, BodyType.json);
  });
}
