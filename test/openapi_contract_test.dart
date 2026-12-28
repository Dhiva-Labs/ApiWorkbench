import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/services/openapi_contract.dart';
import 'package:api_workbench/services/openapi_fetch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/temp_dir.dart';

String fixture(String name) => File('test/fixtures/$name').readAsStringSync();

/// The violations of a response, as `path: message` lines.
List<String> lines(ContractResult r) => [for (final v in r.violations) '$v'];

const json = {'Content-Type': 'application/json'};

Map<String, dynamic> pet([Map<String, dynamic> extra = const {}]) =>
    {'id': 1, 'name': 'Rex', 'password': 'not in responses', ...extra}
      ..remove('password');

void main() {
  group('Petstore (OpenAPI 3.0)', () {
    late OpenApiContract c;
    setUpAll(() {
      c = OpenApiContract.parse(fixture('openapi/contract_petstore30.yaml'));
    });

    ContractResult getPet(
      Object? body, {
      int status = 200,
      Map<String, String> headers = json,
    }) => c.validateResponse(
      method: 'GET',
      url: 'https://petstore.test/v1/pets/7',
      status: status,
      headers: headers,
      body: body is String ? body : jsonEncode(body),
    );

    group('finding the operation', () {
      test('full URLs, server base paths, queries and plain paths', () {
        for (final url in [
          'https://petstore.test/v1/pets/7?expand=owner#top',
          'http://localhost:8080/v1/pets/7',
          '/v1/pets/7',
          '/pets/7',
          'pets/7',
        ]) {
          final op = c.findOperation('get', url);
          expect('$op', 'GET /pets/{petId}', reason: url);
          expect(op!.pathParams, {'petId': '7'}, reason: url);
        }
      });

      test('a literal segment wins over a template', () {
        expect('${c.findOperation('GET', '/pets/mine')}', 'GET /pets/mine');
        expect('${c.findOperation('GET', '/pets/mine2')}', 'GET /pets/{petId}');
      });

      test('mixed segments and a trailing slash', () {
        final op = c.findOperation('GET', '/files/report.pdf');
        expect(op!.path, '/files/{name}.{ext}');
        expect(op.pathParams, {'name': 'report', 'ext': 'pdf'});
        expect('${c.findOperation('GET', '/pets/')}', 'GET /pets');
      });

      test('unknown paths and methods are violations, not a pass', () {
        final none = c.validateResponse(
          method: 'GET',
          url: '/owners',
          status: 200,
        );
        expect(none.matched, isFalse);
        expect(none.ok, isFalse);
        expect(
          none.violations.single.kind,
          ContractViolationKind.unknownOperation,
        );
        expect(lines(none), [
          'request: no path in the document matches GET /owners',
        ]);

        final method = c.validateResponse(
          method: 'PATCH',
          url: '/pets/1',
          status: 200,
        );
        expect(method.matched, isFalse);
        expect(lines(method), [
          'request: PATCH is not documented for /pets/{petId}',
        ]);
        expect(c.findOperation('PATCH', '/pets/1'), isNull);
      });
    });

    group('status codes', () {
      test('exact, range and default', () {
        expect(getPet(pet()).response, '200');
        expect(
          getPet({'code': 404, 'message': 'gone'}, status: 404).response,
          '404',
        );
        final created = c.validateResponse(
          method: 'POST',
          url: '/pets',
          status: 422,
          headers: json,
          body: '{"code": 422, "message": "bad"}',
        );
        expect(created.response, '4XX');
        expect(created.ok, isTrue);
        final list = c.validateResponse(
          method: 'GET',
          url: '/pets',
          status: 503,
          headers: json,
          body: '{"code": 503, "message": "down"}',
        );
        expect(list.response, 'default');
        expect(list.ok, isTrue);
      });

      test('an undocumented status code', () {
        final r = getPet('', status: 500);
        expect(r.matched, isTrue);
        expect(
          r.violations.single.kind,
          ContractViolationKind.undocumentedStatus,
        );
        expect(lines(r), [
          'status: status 500 is not documented for GET /pets/{petId} '
              '(documented: 200, 404)',
        ]);
      });

      test('a documented response without a body', () {
        final r = c.validateResponse(
          method: 'DELETE',
          url: '/pets/1',
          status: 204,
        );
        expect(r.ok, isTrue);
      });
    });

    group('content types', () {
      test('parameters are ignored', () {
        final r = getPet(
          pet(),
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
        expect(r.ok, isTrue, reason: '${r.violations}');
        expect(r.mediaType, 'application/json');
      });

      test('an undocumented content type', () {
        final r = getPet('<html/>', headers: {'Content-Type': 'text/html'});
        expect(r.violations.single.kind, ContractViolationKind.contentType);
        expect(lines(r), [
          'headers.Content-Type: text/html is not documented for 200 '
              '(documented: application/json, application/xml)',
        ]);
      });

      test('a missing content type', () {
        final r = getPet(pet(), headers: {});
        expect(lines(r), [
          'headers.Content-Type: missing; expected application/json or application/xml',
        ]);
      });

      test('XML is accepted but not checked further', () {
        expect(
          getPet('<Pet/>', headers: {'Content-Type': 'application/xml'}).ok,
          isTrue,
        );
      });

      test('a +json type and */*', () {
        final cat = c.validateResponse(
          method: 'GET',
          url: '/categories/1',
          status: 200,
          contentType: 'application/vnd.petstore+json',
          body: '{"name": ""}',
        );
        expect(lines(cat), [
          'body.name: must be at least 1 character long, got 0',
        ]);
        final file = c.validateResponse(
          method: 'GET',
          url: '/files/a.bin',
          status: 200,
          contentType: 'application/octet-stream',
          body: 'bytes',
        );
        expect(file.ok, isTrue);
        expect(file.mediaType, '*/*');
      });

      test('a text body is checked as text', () {
        final r = c.validateResponse(
          method: 'GET',
          url: '/categories/1',
          status: 200,
          contentType: 'text/plain',
          body: 'much too long for this',
        );
        expect(lines(r), ['body: must be at most 10 characters long, got 22']);
      });

      test('a missing body', () {
        final r = getPet('');
        expect(lines(r), ['body: expected a application/json body, got none']);
      });

      test('HEAD is checked as GET, without a body', () {
        final r = c.validateResponse(
          method: 'HEAD',
          url: '/pets/1',
          status: 200,
          headers: json,
        );
        expect(r.violations, isEmpty);
        expect(r.operation, 'GET /pets/{petId}');
        expect(
          c
              .validateResponse(method: 'HEAD', url: '/pets/1', status: 500)
              .violations
              .single
              .kind,
          ContractViolationKind.undocumentedStatus,
        );
      });
    });

    group('headers', () {
      ContractResult list(Map<String, String> headers) => c.validateResponse(
        method: 'GET',
        url: '/pets',
        status: 200,
        headers: {...json, ...headers},
        body: '{"items": []}',
      );

      test('a required header, in any case', () {
        expect(list({'x-rate-limit': '10'}).ok, isTrue);
        final missing = list({});
        expect(
          missing.violations.single.kind,
          ContractViolationKind.missingHeader,
        );
        expect(lines(missing), [
          'headers.X-Rate-Limit: required header is missing',
        ]);
      });

      test('header values are checked as their type', () {
        final r = list({'X-Rate-Limit': '-1', 'X-Next': 'not a uri'});
        expect(r.violations.map((v) => v.kind).toSet(), {
          ContractViolationKind.header,
        });
        expect(lines(r), [
          'headers.X-Next: "not a uri" is not a valid uri',
          'headers.X-Rate-Limit: must be at least 0, got -1',
        ]);
        expect(lines(list({'X-Rate-Limit': 'many'})), [
          'headers.X-Rate-Limit: expected integer, got string',
        ]);
      });
    });

    group('bodies', () {
      test('a valid pet', () {
        final r = getPet(
          pet({
            'tag': null,
            'status': 'sold',
            'born': '2020-02-29',
            'price': 12.5,
            'photoUrls': ['https://img.test/1.png'],
            'owner': {
              'email': 'a@b.test',
              'id': '3fa85f64-5717-4562-b3fc-2c963f66afa6',
            },
            'updated': '2024-01-15T10:30:00.123+05:30',
          }),
        );
        expect(r.ok, isTrue, reason: '${r.violations}');
        expect(r.operation, 'GET /pets/{petId}');
      });

      test('the path of a wrong value deep in a list', () {
        final items = [
          for (var i = 0; i < 5; i++)
            pet({'id': i, 'price': i == 3 ? '9.99' : 9.99}),
        ];
        final r = c.validateResponse(
          method: 'GET',
          url: '/pets',
          status: 200,
          headers: {...json, 'X-Rate-Limit': '1'},
          body: jsonEncode({'items': items}),
        );
        expect(lines(r), ['body.items[3].price: expected number, got string']);
        expect(r.violations.single.kind, ContractViolationKind.body);
      });

      test('required, additional properties and enums', () {
        final r = getPet({'name': 'Rex', 'colour': 'red', 'status': 'lost'});
        expect(lines(r), [
          'body.id: required property is missing',
          // Then in the order of the body.
          'body.colour: property is not allowed',
          'body.status: expected one of "available", "pending", "sold"; got "lost"',
        ]);
      });

      test('writeOnly properties are not required in a response', () {
        expect(getPet(pet()).ok, isTrue);
        // ... and readOnly ones not in a request.
        final pets = (c.doc['components'] as Map)['schemas']['Pet'];
        expect(
          c.validateValue(
            {'name': 'Rex', 'password': 'x'},
            pets,
            response: false,
          ),
          isEmpty,
        );
        expect(
          c
              .validateValue({'name': 'Rex'}, pets, response: false)
              .map((v) => '$v'),
          ['body.password: required property is missing'],
        );
      });

      test('nullable in 3.0', () {
        expect(getPet(pet({'tag': null})).ok, isTrue);
        expect(lines(getPet(pet({'name': null}))), [
          'body.name: expected string, got null',
        ]);
      });

      test('3.0 exclusiveMinimum is a boolean', () {
        expect(lines(getPet(pet({'price': 0}))), [
          'body.price: must be greater than 0, got 0',
        ]);
        expect(lines(getPet(pet({'price': 1.234}))), [
          'body.price: must be a multiple of 0.01, got 1.234',
        ]);
        expect(getPet(pet({'price': 0.3})).ok, isTrue);
      });

      test('strings: length counts characters, patterns and formats', () {
        expect(getPet(pet({'name': '🐶' * 20})).ok, isTrue);
        expect(lines(getPet(pet({'name': 'x' * 21}))), [
          'body.name: must be at most 20 characters long, got 21',
        ]);
        final bad = getPet(
          pet({
            'born': '2021-02-29',
            'updated': '2024-01-15 10:30',
            'photoUrls': ['not a uri'],
            'owner': {
              'email': 'nobody',
              'id': 'abc',
              'address': {'zip': '1234'},
            },
          }),
        );
        expect(lines(bad), [
          'body.born: "2021-02-29" is not a valid date',
          'body.updated: "2024-01-15 10:30" is not a valid date-time',
          'body.photoUrls[0]: "not a uri" is not a valid uri',
          'body.owner.email: "nobody" is not a valid email',
          'body.owner.id: "abc" is not a valid uuid',
          'body.owner.address.zip: does not match the pattern ^[0-9]{5}\$',
        ]);
      });

      test(r'3.0 ignores keywords beside a $ref', () {
        expect(
          getPet(
            pet({
              'owner': {'email': 'a@b.test', 'address': {}},
            }),
          ).ok,
          isTrue,
        );
      });

      test('arrays: maxItems and uniqueItems', () {
        expect(
          lines(
            getPet(
              pet({
                'photoUrls': [
                  'https://a.test',
                  'https://b.test',
                  'https://c.test',
                  'https://d.test',
                ],
              }),
            ),
          ),
          ['body.photoUrls: must have at most 3 items, got 4'],
        );
        final mine = c.validateResponse(
          method: 'GET',
          url: '/pets/mine',
          status: 200,
          headers: json,
          body: '[1, 2, 1.0]',
        );
        expect(lines(mine), [
          'body: items must be unique; items 0 and 2 are equal',
        ]);
      });

      test('integers: 2.0 is one, 2.5 is not, int32 range', () {
        expect(getPet(pet({'id': 2.0})).ok, isTrue);
        expect(lines(getPet(pet({'id': 2.5}))), [
          'body.id: expected integer, got number',
        ]);
        final r = getPet({'code': 3000000000, 'message': 'x'}, status: 404);
        expect(lines(r), ['body.code: 3000000000 does not fit in an int32']);
      });

      test('a discriminator picks the alternative', () {
        ContractResult animal(Object body) => c.validateResponse(
          method: 'GET',
          url: '/animals/1',
          status: 200,
          headers: json,
          body: jsonEncode(body),
        );
        expect(animal({'petType': 'Cat', 'lives': 9}).ok, isTrue);
        expect(animal({'petType': 'doggo', 'bark': true}).ok, isTrue);
        expect(lines(animal({'petType': 'Cat', 'lives': 10})), [
          'body.lives: must be at most 9, got 10',
        ]);
        // Schema names still work next to a mapping.
        expect(animal({'petType': 'Dog', 'bark': true}).ok, isTrue);
        expect(lines(animal({'petType': 'Bird', 'wings': 2})), [
          'body.petType: "Bird" is not a known value (doggo, Dog, Cat)',
        ]);
        expect(lines(animal({'bark': true})), [
          'body.petType: the discriminator property is missing',
        ]);
      });

      test('recursive schemas', () {
        Map<String, dynamic> tree(int depth, {bool broken = false}) => {
          'name': depth == 0 && broken ? '' : 'level $depth',
          if (depth > 0)
            'children': [tree(depth - 1), tree(depth - 1, broken: broken)],
        };
        ContractResult cat(Object body) => c.validateResponse(
          method: 'GET',
          url: '/categories/1',
          status: 200,
          contentType: 'application/vnd.petstore+json',
          body: jsonEncode(body),
        );
        expect(cat(tree(6)).ok, isTrue);
        expect(lines(cat(tree(3, broken: true))), [
          'body.children[1].children[1].children[1].name: '
              'must be at least 1 character long, got 0',
        ]);
      });

      test('invalid JSON', () {
        final r = getPet('{"id": 1,');
        expect(r.violations.single.kind, ContractViolationKind.invalidJson);
        expect(r.violations.single.path, 'body');
      });

      test('an already decoded body is used as it is', () {
        final r = c.validateResponse(
          method: 'GET',
          url: '/pets/1',
          status: 200,
          headers: json,
          decodedBody: {'id': 'one', 'name': 'Rex'},
        );
        expect(lines(r), ['body.id: expected integer, got string']);
        final none = c.validateResponse(
          method: 'GET',
          url: '/pets/1',
          status: 404,
          headers: json,
          decodedBody: null,
        );
        expect(lines(none), ['body: expected object, got null']);
      });

      test('violations are capped', () {
        final items = [
          for (var i = 0; i < 40; i++) {'id': 'x$i'},
        ];
        final r = c.validateResponse(
          method: 'GET',
          url: '/pets',
          status: 200,
          headers: {...json, 'X-Rate-Limit': '0'},
          body: jsonEncode({'items': items}),
          maxViolations: 5,
        );
        expect(r.violations, hasLength(5));
        expect(r.truncated, isTrue);
      });
    });
  });

  group('Stripe-like (OpenAPI 3.1)', () {
    late OpenApiContract c;
    setUpAll(() {
      c = OpenApiContract.parse(fixture('openapi/contract_stripe31.json'));
    });

    Map<String, dynamic> customer([Map<String, dynamic> extra = const {}]) => {
      'id': 'cus_NffrFeUfNV2Hib',
      'object': 'customer',
      'created': 1680893993,
      'livemode': false,
      'email': 'jennyrosen@example.com',
      'balance': 0,
      'currency': null,
      'metadata': {'order_id': '6735'},
      'address': null,
      'default_source': null,
      'invoice_settings': {'custom_fields': null},
      ...extra,
    };

    ContractResult get(
      String url,
      Object body, {
      int status = 200,
      Map<String, String>? headers,
    }) => c.validateResponse(
      method: 'GET',
      url: url,
      status: status,
      headers: headers ?? {...json, 'Request-Id': 'req_abc123'},
      body: jsonEncode(body),
    );

    test('a valid list and a valid customer', () {
      final list = get('https://api.payments.test/v1/customers?limit=3', {
        'object': 'list',
        'url': '/v1/customers',
        'has_more': false,
        'data': [
          customer(),
          customer({
            'email': null,
            'currency': 'usd',
            'address': {
              'line1': '1 Main St',
              'postal_code': null,
              'country': 'US',
            },
            'default_source': {
              'id': 'card_1',
              'object': 'card',
              'last4': '4242',
            },
            'invoice_settings': {
              'custom_fields': [
                {'name': 'PO', 'value': '123'},
              ],
            },
          }),
          customer({'default_source': 'card_1'}),
        ],
      });
      expect(list.ok, isTrue, reason: '${list.violations}');
      expect(list.operation, 'GET /v1/customers');
    });

    test('const, type lists and nullable values', () {
      final r = get(
        '/v1/customers/cus_1',
        customer({
          'object': 'charge',
          'email': 7,
          'currency': 'us',
          'metadata': {'a': 1},
        }),
      );
      expect(lines(r), [
        'body.object: expected "customer", got "charge"',
        'body.email: expected string or null, got integer',
        'body.currency: must be at least 3 characters long, got 2',
        'body.metadata.a: expected string, got integer',
      ]);
    });

    test('anyOf reports the closest alternative', () {
      final r = get(
        '/v1/customers/cus_1',
        customer({
          'default_source': {'id': 'card_1', 'object': 'card', 'last4': '42'},
        }),
      );
      expect(lines(r), [
        'body.default_source.last4: does not match the pattern ^[0-9]{4}\$',
      ]);
      final wrong = get('/v1/customers/cus_1', customer({'default_source': 5}));
      expect(lines(wrong), [
        'body.default_source: does not match any of the 4 anyOf alternatives',
      ]);
    });

    test('the request id header is required and has a pattern', () {
      expect(lines(get('/v1/customers/cus_1', customer(), headers: json)), [
        'headers.Request-Id: required header is missing',
      ]);
      expect(
        lines(
          get(
            '/v1/customers/cus_1',
            customer(),
            headers: {...json, 'Request-Id': 'abc'},
          ),
        ),
        ['headers.Request-Id: does not match the pattern ^req_[A-Za-z0-9]+\$'],
      );
    });

    test('default error responses', () {
      final r = get('/v1/customers/cus_1', {
        'error': {'type': 'rate_limit', 'param': null},
      }, status: 429);
      expect(r.response, 'default');
      expect(lines(r), [
        'body.error.type: expected one of "api_error", "card_error", '
            '"invalid_request_error"; got "rate_limit"',
      ]);
    });

    test('additionalProperties false on the list', () {
      final r = get('/v1/customers', {
        'object': 'list',
        'url': '/v2/customers',
        'has_more': 'no',
        'data': [],
        'next_page': 'x',
      });
      expect(lines(r), [
        'body.url: does not match the pattern ^/v1/customers',
        'body.has_more: expected boolean, got string',
        'body.next_page: property is not allowed',
      ]);
    });

    test('a discriminator without a mapping uses schema names', () {
      ContractResult pm(Object body) => c.validateResponse(
        method: 'GET',
        url: '/v1/payment_methods/pm_1',
        status: 201,
        headers: json,
        body: jsonEncode(body),
      );
      expect(
        pm({
          'id': 'pm_1',
          'type': 'pm_sepa',
          'sepa_debit': {'last4': '3000'},
        }).ok,
        isTrue,
      );
      expect(
        pm({
          'id': 'pm_1',
          'type': 'pm_card',
          'card': {'id': 'c', 'object': 'card', 'last4': '4242'},
        }).response,
        '2XX',
      );
      expect(lines(pm({'id': 'pm_1', 'type': 'pm_card'})), [
        'body.card: required property is missing',
      ]);
      expect(lines(pm({'id': 'pm_1', 'type': 'paypal'})), [
        'body.type: "paypal" is not a known value (pm_card, pm_sepa)',
      ]);
    });

    test('2020-12 keywords', () {
      ContractResult points(Map<String, dynamic> body) => c.validateResponse(
        method: 'GET',
        url: '/v1/points',
        status: 200,
        headers: json,
        body: jsonEncode(body),
      );
      expect(
        points({
          'point': [1, 2.5],
          'tags': ['primary', 'other'],
          'labels': {'a_b': 'x', 'x_count': 3},
          'card': {'number': '4242', 'exp_month': 1, 'exp_year': 2030},
          'shipping': {'country': 'US', 'state': 'CA'},
          'amount': 999,
          'ratio': 0.75,
          'nothing': null,
          'extended': {'line1': 'x'},
        }).ok,
        isTrue,
      );
      expect(
        lines(
          points({
            'point': [1, 'two', 3],
            'tags': ['primary', 'primary'],
            'labels': {'Bad-Key': 'x', 'x_count': 'three'},
            'card': {'number': '4242'},
            'shipping': {'country': 'US'},
            'amount': 0,
            'ratio': 0.3,
            'nothing': 0,
            'extended': {},
          }),
        ),
        [
          'body.point[1]: expected number, got string',
          'body.point[2]: is not allowed here',
          'body.tags: must contain at most 1 item matching "contains", got 2',
          'body.labels.x_count: expected integer, got string',
          'body.labels.Bad-Key: does not match the pattern ^[a-z_]+\$',
          'body.card.exp_month: required when "number" is present',
          'body.card.exp_year: required when "number" is present',
          'body.shipping.state: required property is missing',
          'body.amount: must be greater than 0, got 0',
          'body.ratio: must be a multiple of 0.25, got 0.3',
          'body.nothing: expected null, got integer',
          // 3.1 applies keywords beside a $ref.
          'body.extended.line1: required property is missing',
        ],
      );
      expect(
        lines(
          points({
            'shipping': {'country': 'FR', 'state': 'x'},
          }),
        ),
        ['body.shipping: must not match the "not" schema'],
      );
    });
  });

  group('Swagger 2.0', () {
    late OpenApiContract c;
    setUpAll(() {
      c = OpenApiContract.parse(fixture('openapi/contract_swagger20.json'));
    });

    test('schema and produces on the response, basePath', () {
      final ok = c.validateResponse(
        method: 'GET',
        url: 'https://legacy.test/api/users/1',
        status: 200,
        headers: {...json, 'X-Total': '3'},
        body: '{"id": 1, "name": "Ann", "nickname": null, "age": 30}',
      );
      expect(ok.ok, isTrue, reason: '${ok.violations}');
      final bad = c.validateResponse(
        method: 'GET',
        url: '/api/users/1',
        status: 200,
        headers: {'Content-Type': 'text/plain', 'X-Total': 'lots'},
        body: 'x',
      );
      expect(lines(bad), [
        'headers.X-Total: expected integer, got string',
        'headers.Content-Type: text/plain is not documented for 200 '
            '(documented: application/json)',
      ]);
      expect(
        lines(
          c.validateResponse(
            method: 'GET',
            url: '/api/users/1',
            status: 200,
            headers: json,
            body: '{"id": 1, "name": "Ann", "age": 150}',
          ),
        ),
        ['body.age: must be less than 150, got 150'],
      );
    });
  });

  group('problems in the document', () {
    OpenApiContract doc(Map<String, dynamic> schemas, Object schema) =>
        OpenApiContract({
          'openapi': '3.1.0',
          'info': {'title': 'T', 'version': '1'},
          'paths': {
            '/x': {
              'get': {
                'responses': {
                  '200': {
                    'description': 'ok',
                    'content': {
                      'application/json': {'schema': schema},
                    },
                  },
                },
              },
            },
          },
          'components': {'schemas': schemas},
        });

    List<String> check(OpenApiContract c, Object? body) => lines(
      c.validateResponse(
        method: 'GET',
        url: '/x',
        status: 200,
        headers: json,
        body: jsonEncode(body),
      ),
    );

    test('a reference to nothing is reported once', () {
      final c = doc({}, {
        'type': 'array',
        'items': {r'$ref': '#/components/schemas/Missing'},
      });
      final r = c.validateResponse(
        method: 'GET',
        url: '/x',
        status: 200,
        headers: json,
        body: '[1, 2, 3]',
      );
      expect(r.violations.single.kind, ContractViolationKind.specError);
      expect(
        '${r.violations.single}',
        'body[0]: the schema reference #/components/schemas/Missing could not be resolved',
      );
    });

    test('a reference with an escape that is not UTF-8 is unresolved, not '
        'a crash', () {
      final c = doc({}, {r'$ref': '#/components/schemas/%ff'});
      expect(check(c, {}), [
        'body: the schema reference #/components/schemas/%ff could not be '
            'resolved',
      ]);
      // A schema that really has such a name is found by it.
      final named = doc(
        {
          '%ff': {'type': 'integer'},
        },
        {r'$ref': '#/components/schemas/%ff'},
      );
      expect(check(named, 'x'), ['body: expected integer, got string']);
    });

    test('a pattern that is not a regular expression', () {
      final c = doc({}, {'type': 'string', 'pattern': '(['});
      expect(check(c, 'x'), [
        'body: the pattern ([ in the document is not a valid regular expression',
      ]);
    });

    test('references that only point at each other end', () {
      final c = doc(
        {
          'A': {r'$ref': '#/components/schemas/B'},
          'B': {
            'allOf': [
              {r'$ref': '#/components/schemas/A'},
            ],
          },
        },
        {r'$ref': '#/components/schemas/A'},
      );
      expect(check(c, {}), [
        'body: the schema refers back to itself without reading any more of '
            'the value (a reference cycle), so it cannot be checked',
      ]);
    });

    test('a cycle through oneOf ends at once and is reported as the '
        "document's mistake", () {
      // Pet is "one of: Cat" and Cat is "all of: Pet and ...": neither
      // ever looks at the value.
      final c = doc(
        {
          'Pet': {
            'oneOf': [
              {r'$ref': '#/components/schemas/Cat'},
            ],
          },
          'Cat': {
            'allOf': [
              {r'$ref': '#/components/schemas/Pet'},
              {'type': 'object'},
            ],
          },
        },
        {r'$ref': '#/components/schemas/Pet'},
      );
      final watch = Stopwatch()..start();
      final r = c.validateResponse(
        method: 'GET',
        url: '/x',
        status: 200,
        headers: json,
        body: '{"name": "Tom"}',
      );
      watch.stop();
      expect(lines(r), [
        'body: the schema refers back to itself without reading any more of '
            'the value (a reference cycle), so it cannot be checked',
        'body: does not match any of the 1 oneOf alternatives',
      ]);
      expect(r.violations.first.kind, ContractViolationKind.specError);
      // It used to take about 2^200 steps; this is generous for any machine.
      expect(watch.elapsedMilliseconds, lessThan(5000));
    });

    test('a discriminator mapping that names its own schema ends too', () {
      final c = doc(
        {
          'Pet': {
            'oneOf': [
              {r'$ref': '#/components/schemas/Dog'},
            ],
            'discriminator': {
              'propertyName': 'kind',
              'mapping': {'pet': '#/components/schemas/Pet'},
            },
          },
          'Dog': {'type': 'object'},
        },
        {r'$ref': '#/components/schemas/Pet'},
      );
      expect(check(c, {'kind': 'pet'}).single, contains('a reference cycle'));
    });

    test('a schema that comes back to itself on another part of the value '
        'is not a cycle', () {
      final c = doc(
        {
          'Tree': {
            'oneOf': [
              {'type': 'integer'},
              {
                'type': 'array',
                'items': {r'$ref': '#/components/schemas/Tree'},
              },
            ],
          },
        },
        {r'$ref': '#/components/schemas/Tree'},
      );
      // The same number, and equal lists, at several places.
      expect(
        check(c, [
          5,
          [5, 5],
          [5, 5],
          [
            [5],
            [5],
          ],
          5,
        ]),
        isEmpty,
      );
      expect(check(c, [5, []]), isEmpty);
      expect(check(c, [5, 'five']), [
        'body[1]: does not match any of the 2 oneOf alternatives',
      ]);
    });

    test('a mistake deep inside nested oneOf is found without checking '
        'every level twice', () {
      final c = doc(
        {
          'Node': {
            'oneOf': [
              {'type': 'integer'},
              {
                'type': 'object',
                'required': ['child'],
                'properties': {
                  'child': {r'$ref': '#/components/schemas/Node'},
                },
              },
            ],
          },
        },
        {r'$ref': '#/components/schemas/Node'},
      );
      Object? nested(Object? leaf, int depth) {
        var v = leaf;
        for (var i = 0; i < depth; i++) {
          v = {'child': v};
        }
        return v;
      }

      expect(check(c, nested(7, 40)), isEmpty);
      // 40 levels took 2^40 checks before: hours. Now it is a moment.
      final watch = Stopwatch()..start();
      final got = check(c, nested('not a number', 40));
      watch.stop();
      expect(got, [
        'body${'.child' * 40}: does not match any of the 2 oneOf alternatives',
      ]);
      expect(watch.elapsedMilliseconds, lessThan(5000));
    });

    test('very deep data does not overflow the stack', () {
      final c = doc(
        {
          'Node': {
            'type': 'object',
            'properties': {
              'next': {r'$ref': '#/components/schemas/Node'},
            },
          },
        },
        {r'$ref': '#/components/schemas/Node'},
      );
      Object? deep = {};
      for (var i = 0; i < 2000; i++) {
        deep = {'next': deep};
      }
      final got = check(c, deep);
      expect(got.single, endsWith('nested too deeply to check'));
    });

    test(
      r'3.0: nullable beside a $ref is honoured, other keywords are not',
      () {
        final c = OpenApiContract({
          'openapi': '3.0.3',
          'info': {'title': 'T', 'version': '1'},
          'paths': {
            '/x': {
              'get': {
                'responses': {
                  '200': {
                    'description': 'ok',
                    'content': {
                      'application/json': {
                        'schema': {
                          'type': 'object',
                          'properties': {
                            'a': {
                              r'$ref': '#/components/schemas/S',
                              'nullable': true,
                              'maxLength': 1,
                            },
                          },
                        },
                      },
                    },
                  },
                },
              },
            },
          },
          'components': {
            'schemas': {
              'S': {'type': 'string'},
            },
          },
        });
        expect(check(c, {'a': null}), isEmpty);
        expect(check(c, {'a': 'long'}), isEmpty);
        expect(check(c, {'a': 1}), ['body.a: expected string, got integer']);
      },
    );

    test('not an OpenAPI document', () {
      expect(() => OpenApiContract({'hello': 1}), throwsFormatException);
      expect(() => OpenApiContract.parse('- a list'), throwsFormatException);
    });
  });

  test('a document bundled from several files', () async {
    final tmp = Directory.systemTemp.createTempSync('aw-contract-');
    addTearDown(() => deleteTempDir(tmp));
    File(p.join(tmp.path, 'openapi.yaml')).writeAsStringSync('''
openapi: 3.0.3
info: {title: T, version: "1"}
paths:
  /pets/{id}:
    get:
      responses:
        "200":
          description: ok
          content:
            application/json:
              schema: {\$ref: "schemas/pet.yaml#/Pet"}
''');
    File(p.join(tmp.path, 'schemas', 'pet.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''
Pet:
  type: object
  required: [name]
  properties:
    name: {type: string}
    friend: {\$ref: "#/Pet"}
''');
    final bundle = await loadOpenApiFromFile(p.join(tmp.path, 'openapi.yaml'));
    final c = OpenApiContract(bundle.document);
    final r = c.validateResponse(
      method: 'GET',
      url: '/pets/1',
      status: 200,
      headers: json,
      body: '{"name": "a", "friend": {"name": 1}}',
    );
    expect(lines(r), ['body.friend.name: expected string, got integer']);
  });

  test('fast enough for load tests', () {
    final c = OpenApiContract.parse(fixture('openapi/contract_stripe31.json'));
    final body = jsonEncode({
      'object': 'list',
      'url': '/v1/customers',
      'has_more': true,
      'data': [
        for (var i = 0; i < 20; i++)
          {
            'id': 'cus_$i',
            'object': 'customer',
            'created': 1680893993 + i,
            'livemode': false,
            'email': 'user$i@example.com',
            'metadata': {'n': '$i'},
            'address': {'line1': 'x', 'country': 'GB'},
            'default_source': {
              'id': 'card_$i',
              'object': 'card',
              'last4': '4242',
            },
          },
      ],
    });
    final decoded = jsonDecode(body);
    const headers = {...json, 'Request-Id': 'req_1'};
    final watch = Stopwatch()..start();
    const n = 5000;
    for (var i = 0; i < n; i++) {
      final r = c.validateResponse(
        method: 'GET',
        url: 'https://api.payments.test/v1/customers?page=$i',
        status: 200,
        headers: headers,
        decodedBody: decoded,
      );
      if (!r.ok) fail('${r.violations}');
    }
    watch.stop();
    // 100,000 customers checked; well under a millisecond per response.
    expect(watch.elapsedMilliseconds, lessThan(15000));
    // ignore: avoid_print
    print('contract: $n responses in ${watch.elapsedMilliseconds} ms');
  });

  test('the OpenAPI services never load Flutter', () {
    final directive = RegExp(
      r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''',
      multiLine: true,
    );
    final seen = <String>{};
    final queue = [
      for (final f in [
        'openapi_contract.dart',
        'openapi_fetch.dart',
        'openapi_sync.dart',
        'openapi_import.dart',
        'openapi_export.dart',
      ])
        File('lib/services/$f').absolute.path,
    ];
    final outside = <String>{};
    while (queue.isNotEmpty) {
      final path = queue.removeLast();
      if (!seen.add(path)) continue;
      for (final m in directive.allMatches(File(path).readAsStringSync())) {
        final uri = m.group(1)!;
        if (uri.startsWith('package:api_workbench/')) {
          queue.add(
            File(
              'lib/${uri.substring('package:api_workbench/'.length)}',
            ).absolute.path,
          );
        } else if (!uri.contains(':')) {
          queue.add(File(path).parent.uri.resolve(uri).toFilePath());
        } else {
          outside.add(uri);
        }
      }
    }
    expect(
      outside.where((u) => u.startsWith('package:flutter') || u == 'dart:ui'),
      isEmpty,
    );
  });
}
