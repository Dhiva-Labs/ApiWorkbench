import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/import_report.dart';
import 'package:api_workbench/services/openapi_export.dart';
import 'package:api_workbench/services/openapi_import.dart';
import 'package:flutter_test/flutter_test.dart';

String fixture(String name) => File('test/fixtures/$name').readAsStringSync();

CollectionModel importText(String text) =>
    importOpenApi(text).collections.single;

String kvs(List<KV> rows) =>
    rows.map((r) => '${r.enabled ? '' : '!'}${r.key}=${r.value}').join('&');

/// Every schema object in [doc]: under `schema`, `properties`, `items`,
/// `additionalProperties` and the combinators.
List<Map> schemasIn(Object? doc) {
  final out = <Map>[];
  void schema(Object? s) {
    if (s is! Map) return;
    out.add(s);
    final props = s['properties'];
    if (props is Map) props.values.forEach(schema);
    schema(s['items']);
    schema(s['additionalProperties']);
    for (final k in ['allOf', 'anyOf', 'oneOf']) {
      final l = s[k];
      if (l is List) l.forEach(schema);
    }
  }

  void walk(Object? n) {
    if (n is Map) {
      n.forEach((k, v) {
        if (k == 'schema') {
          schema(v);
        } else {
          walk(v);
        }
      });
    } else if (n is List) {
      n.forEach(walk);
    }
  }

  walk(doc);
  return out;
}

/// Whether [key] appears anywhere in [n].
bool hasKey(Object? n, String key) {
  if (n is Map) {
    return n.containsKey(key) || n.values.any((v) => hasKey(v, key));
  }
  if (n is List) return n.any((v) => hasKey(v, key));
  return false;
}

void sameRequest(RequestModel a, RequestModel b) {
  final where = '${a.method} ${a.name}';
  expect(b.name, a.name, reason: where);
  expect(b.method, a.method, reason: where);
  expect(b.url, a.url, reason: where);
  expect(b.folder, a.folder, reason: where);
  expect(b.description, a.description, reason: where);
  expect(kvs(b.params), kvs(a.params), reason: where);
  expect(kvs(b.headers), kvs(a.headers), reason: where);
  expect(kvs(b.pathVariables), kvs(a.pathVariables), reason: where);
  expect(b.bodyType, a.bodyType, reason: where);
  if (a.bodyType == BodyType.json && a.body.isNotEmpty) {
    expect(jsonDecode(b.body), jsonDecode(a.body), reason: where);
  } else {
    expect(b.body, a.body, reason: where);
  }
  expect(kvs(b.formFields), kvs(a.formFields), reason: where);
  expect(
    b.formFields.map((f) => f.isFile),
    a.formFields.map((f) => f.isFile),
    reason: where,
  );
  expect(b.auth.type, a.auth.type, reason: where);
  expect(b.auth.params, a.auth.params, reason: where);
  expect(
    b.examples.map((e) => '${e.statusCode} ${e.name}'),
    a.examples.map((e) => '${e.statusCode} ${e.name}'),
    reason: where,
  );
}

const webhookSpec = '''
openapi: 3.1.0
info: {title: Hooks, version: "1"}
servers: [{url: https://api.example.com}]
security: [{bearerAuth: []}]
paths:
  /pets:
    get:
      operationId: listPets
      responses:
        "200": {description: ok}
webhooks:
  newPet:
    post:
      summary: New pet
      description: Sent when a pet is added.
      parameters:
        - {name: X-Signature, in: header, required: true, schema: {type: string}, example: sha256=abc}
      requestBody:
        content:
          application/json:
            schema: {\$ref: "#/components/schemas/Pet"}
            example: {id: 7, name: Rex, tag: null}
      responses:
        "200":
          description: Received
          content:
            application/json:
              example: {ok: true}
  petGone:
    post:
      requestBody:
        content:
          application/json:
            schema:
              type: object
              properties:
                id: {type: integer, examples: [42]}
      responses:
        "204": {description: ok}
    put:
      responses:
        "204": {description: ok}
components:
  securitySchemes:
    bearerAuth: {type: http, scheme: bearer}
  schemas:
    Pet:
      type: object
      required: [id, name]
      properties:
        id: {type: integer}
        name: {type: string}
        tag: {type: [string, "null"]}
''';

void main() {
  group('OpenAPI 3.1 export', () {
    late CollectionModel pets;
    late Map<String, dynamic> doc;
    setUpAll(() {
      pets = importText(fixture('openapi/petstore30.yaml'));
      doc = openApiDocumentMap(pets, version: OpenApiVersion.v31);
    });

    test('declares 3.1 and its JSON Schema dialect', () {
      expect(doc['openapi'], '3.1.0');
      expect(
        doc['jsonSchemaDialect'],
        'https://spec.openapis.org/oas/3.1/dialect/base',
      );
      expect(
        jsonDecode(buildOpenApiDocument(pets))['openapi'],
        '3.0.3',
        reason: 'the default stays 3.0',
      );
      expect(
        importOpenApi(
          buildOpenApiDocument(pets, version: OpenApiVersion.v31),
        ).formats,
        {'OpenAPI 3.1'},
      );
    });

    test('schemas use JSON Schema keywords, never 3.0 ones', () {
      final schemas = schemasIn(doc);
      expect(schemas, isNotEmpty);
      for (final s in schemas) {
        expect(s.containsKey('nullable'), isFalse, reason: '$s');
        expect(s.containsKey('example'), isFalse, reason: '$s');
        expect(s['format'], isNot('binary'), reason: '$s');
      }
      expect(hasKey(doc, 'nullable'), isFalse);
    });

    test('form field examples are arrays in 3.1 and single in 3.0', () {
      final c = CollectionModel(
        name: 'Forms',
        requests: [
          RequestModel(
            name: 'Upload',
            method: 'POST',
            url: 'https://x.test/upload',
            bodyType: BodyType.formData,
            formFields: [
              KV(key: 'title', value: 'Cat'),
              KV(key: 'count', value: '3'),
              KV(key: 'photo', isFile: true),
            ],
          ),
        ],
      );
      Map props(OpenApiVersion v) =>
          openApiDocumentMap(
                c,
                version: v,
              )['paths']['/upload']['post']['requestBody']['content']['multipart/form-data']['schema']['properties']
              as Map;
      final p31 = props(OpenApiVersion.v31);
      expect(p31['title'], {
        'type': 'string',
        'examples': ['Cat'],
      });
      expect(p31['count']['examples'], [3]);
      expect(p31['photo'], {
        'type': 'string',
        'contentMediaType': 'application/octet-stream',
      });
      final p30 = props(OpenApiVersion.v30);
      expect(p30['title'], {'type': 'string', 'example': 'Cat'});
      expect(p30['photo'], {'type': 'string', 'format': 'binary'});

      // Both read back as the same form, file field included.
      for (final v in OpenApiVersion.values) {
        final back = importText(buildOpenApiDocument(c, version: v));
        final r = back.requests.single;
        expect(kvs(r.formFields), 'title=Cat&count=3&photo=', reason: '$v');
        expect(r.formFields.map((f) => f.isFile), [false, false, true]);
      }
    });

    test('a binary body is described by its media type in 3.1', () {
      final c = CollectionModel(
        name: 'Bin',
        requests: [
          RequestModel(
            name: 'Put blob',
            method: 'PUT',
            url: 'https://x.test/blob',
            bodyType: BodyType.binary,
          ),
        ],
      );
      final body = openApiDocumentMap(
        c,
        version: OpenApiVersion.v31,
      )['paths']['/blob']['put']['requestBody'];
      expect(body['content'], {'application/octet-stream': {}});
      final back = importText(
        buildOpenApiDocument(c, version: OpenApiVersion.v31),
      );
      expect(back.requests.single.bodyType, BodyType.binary);
    });
  });

  group('schemas inferred from examples', () {
    test('null values: nullable in 3.0, a "null" type in 3.1', () {
      final value = [
        {'id': 1, 'tag': null, 'gone': null, 'price': 2},
        {'id': 2, 'tag': 'cat', 'gone': null, 'price': 2.5},
      ];
      final s30 = schemaFromValue(value);
      final s31 = schemaFromValue(value, v31: true);
      final p30 = s30['items']['properties'];
      final p31 = s31['items']['properties'];
      expect(p30['tag'], {'type': 'string', 'nullable': true});
      expect(p31['tag'], {
        'type': ['string', 'null'],
      });
      expect(p30['gone'], {'nullable': true});
      expect(p31['gone'], {'type': 'null'});
      // 2 and 2.5 are both numbers.
      expect(p30['price'], {'type': 'number'});
      expect(p31['id'], {'type': 'integer'});
    });

    test('mixed types: anyOf in 3.0, a type list in 3.1', () {
      expect(schemaFromValue(['a', 1])['items'], {
        'anyOf': [
          {'type': 'string'},
          {'type': 'integer'},
        ],
      });
      expect(schemaFromValue(['a', 1, null], v31: true)['items'], {
        'type': ['string', 'integer', 'null'],
      });
    });

    test('an empty array allows any item', () {
      expect(schemaFromValue([]), {'type': 'array', 'items': {}});
    });

    test('response examples of one status are merged', () {
      final c = CollectionModel(
        name: 'R',
        requests: [
          RequestModel(
            name: 'Get',
            url: 'https://x.test/a',
            examples: [
              ResponseExample(
                name: 'one',
                statusCode: 200,
                headers: [KV(key: 'Content-Type', value: 'application/json')],
                body: '{"a": 1, "b": null}',
              ),
              ResponseExample(
                name: 'two',
                statusCode: 200,
                headers: [KV(key: 'Content-Type', value: 'application/json')],
                body: '{"a": 2, "b": "x"}',
              ),
            ],
          ),
        ],
      );
      final schema = openApiDocumentMap(
        c,
        version: OpenApiVersion.v31,
      )['paths']['/a']['get']['responses']['200']['content']['application/json']['schema'];
      expect(schema['properties']['b'], {
        'type': ['string', 'null'],
      });
    });
  });

  group('webhooks', () {
    late ImportReport report;
    late CollectionModel c;
    setUpAll(() {
      report = importOpenApi(webhookSpec);
      c = report.collections.single;
    });

    test('import into a Webhooks folder, sent to {{webhookUrl}}', () {
      final hooks = c.requests.where((r) => r.folder == 'Webhooks').toList();
      expect(hooks.map((r) => '${r.method} ${r.name}'), [
        'POST New pet',
        'POST petGone (POST)',
        'PUT petGone (PUT)',
      ]);
      for (final h in hooks) {
        expect(h.url, '{{webhookUrl}}');
        expect(h.auth.type, AuthType.none, reason: 'not the API token');
      }
      final newPet = hooks.first;
      expect(newPet.description, 'Sent when a pet is added.');
      expect(jsonDecode(newPet.body), {'id': 7, 'name': 'Rex', 'tag': null});
      expect(kvs(newPet.headers), 'X-Signature=sha256=abc');
      expect(newPet.examples.single.statusCode, 200);
      expect(jsonDecode(hooks[1].body), {'id': 42});
      final variable = c.variables.firstWhere((v) => v.key == 'webhookUrl');
      expect(variable.value, isEmpty);
      expect(c.folders['Webhooks']!.description, contains('webhookUrl'));
      expect(report.requests, 4);
      expect(report.folders, 1);
      // The paths still use the API's own auth.
      final list = c.requests.firstWhere((r) => r.name == 'listPets');
      expect(list.auth.type, AuthType.inherit);
    });

    test('a 3.1 document with only webhooks imports', () {
      final only = importText('''
{"openapi": "3.1.0", "info": {"title": "Only hooks", "version": "1"},
 "webhooks": {"ping": {"post": {"responses": {"200": {"description": "ok"}}}}}}
''');
      expect(only.requests.single.url, '{{webhookUrl}}');
    });

    test('a 3.0 document may carry them as x-webhooks', () {
      final c30 = importText('''
{"openapi": "3.0.3", "info": {"title": "T", "version": "1"},
 "paths": {"/a": {"get": {"responses": {}}}},
 "x-webhooks": {"ping": {"post": {"responses": {}}}}}
''');
      expect(c30.requests.last.folder, 'Webhooks');
    });

    test('export to "webhooks" in 3.1 and "x-webhooks" in 3.0', () {
      final d31 = openApiDocumentMap(c, version: OpenApiVersion.v31);
      expect(d31['paths'].keys, ['/pets']);
      expect(d31['webhooks'].keys, ['newPet', 'petGone']);
      expect(d31['webhooks']['petGone'].keys, ['post', 'put']);
      final newPet = d31['webhooks']['newPet']['post'];
      expect(newPet['summary'], 'New pet');
      expect(newPet['requestBody']['content']['application/json']['example'], {
        'id': 7,
        'name': 'Rex',
        'tag': null,
      });
      expect(
        newPet['requestBody']['content']['application/json']['schema']['properties']['tag'],
        {'type': 'null'},
        reason: 'one sample with a null tag says only "null"',
      );
      expect(d31.containsKey('x-webhooks'), isFalse);

      final d30 = openApiDocumentMap(c);
      expect(d30['x-webhooks'].keys, ['newPet', 'petGone']);
      expect(d30.containsKey('webhooks'), isFalse);
    });

    for (final v in OpenApiVersion.values) {
      for (final yaml in [false, true]) {
        test('round trip through ${v.label} ${yaml ? 'YAML' : 'JSON'}', () {
          final back = importText(
            buildOpenApiDocument(c, version: v, yaml: yaml),
          );
          expect(back.requests.length, c.requests.length);
          for (var i = 0; i < c.requests.length; i++) {
            sameRequest(c.requests[i], back.requests[i]);
          }
        });
      }
    }
  });

  group('round trip through 3.1', () {
    for (final name in [
      'openapi/petstore30.yaml',
      'openapi/spec31.json',
      'openapi/swagger20.json',
      'openapi/circular.yaml',
    ]) {
      for (final yaml in [false, true]) {
        test('$name through ${yaml ? 'YAML' : 'JSON'}', () {
          final original = importText(fixture(name));
          final text = buildOpenApiDocument(
            original,
            yaml: yaml,
            version: OpenApiVersion.v31,
          );
          final back = importText(text);
          expect(back.requests.length, original.requests.length);
          for (var i = 0; i < original.requests.length; i++) {
            sameRequest(original.requests[i], back.requests[i]);
          }
        });
      }
    }
  });
}
