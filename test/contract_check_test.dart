import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/assertions.dart';
import 'package:api_workbench/services/contract_check.dart';
import 'package:api_workbench/services/json_store.dart';
import 'package:api_workbench/services/openapi_contract.dart';
import 'package:api_workbench/services/openapi_sync.dart';
import 'package:api_workbench/services/spec_store.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/temp_dir.dart';

/// A small spec: list pets, get one pet.
const petstore = '''
openapi: 3.1.0
info: {title: Pets, version: "1"}
servers: [{url: "https://api.test/v1"}]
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
  /pets/{id}:
    get:
      parameters: [{name: id, in: path, required: true, schema: {type: integer}}]
      responses:
        "200":
          description: ok
          headers:
            X-Rate-Limit: {required: true, schema: {type: integer}}
          content:
            application/json:
              schema: {\$ref: "#/components/schemas/Pet"}
        "404":
          description: missing
components:
  schemas:
    Pet:
      type: object
      required: [id, name]
      properties:
        id: {type: integer}
        name: {type: string}
''';

ResponseData _json(
  Object body, {
  int status = 200,
  Map<String, List<String>> headers = const {},
}) => ResponseData(
  statusCode: status,
  headers: {
    'content-type': ['application/json'],
    ...headers,
  },
  bodyBytes: utf8.encode(jsonEncode(body)),
  durationMs: 5,
);

/// An in-memory [JsonStore].
class MemoryStore implements JsonStore {
  final docs = <String, String>{};

  @override
  Future<Object?> readJson(String name) async {
    final t = docs[name];
    return t == null ? null : jsonDecode(t);
  }

  @override
  Future<void> writeJson(String name, Object data) async {
    docs[name] = jsonEncode(data);
  }
}

void main() {
  final spec = ContractSpec(OpenApiContract.parse(petstore), source: 'p.yaml');
  final check = AssertionModel(kind: AssertKind.matchesSpec);

  AssertionResult run(
    ResponseData res, {
    String method = 'GET',
    String url = 'https://api.test/v1/pets/7',
    ContractSpec? with_,
    bool every = false,
    List<AssertionModel>? assertions,
  }) {
    final out = evaluateAssertions(
      RequestModel(url: url, assertions: assertions ?? [check]),
      res,
      context: CheckContext(
        method: method,
        url: url,
        spec: with_ ?? spec,
        checkEveryResponse: every,
      ),
    );
    return out.last;
  }

  group('Matches the OpenAPI spec', () {
    test('passes when the operation, status, headers and body fit', () {
      final r = run(
        _json(
          {'id': 7, 'name': 'Rex'},
          headers: {
            'X-Rate-Limit': ['10'],
          },
        ),
      );
      expect(r.pass, isTrue, reason: r.message);
      expect(r.skipped, isFalse);
      expect(r.message, 'matches GET /pets/{id} (200, application/json)');
    });

    test('fails with each problem listed', () {
      final r = run(_json({'id': 'seven'}));
      expect(r.pass, isFalse);
      expect(r.message, '3 problems with GET /pets/{id}');
      expect(r.details.join('\n'), contains('headers.X-Rate-Limit'));
      expect(r.details.join('\n'), contains('body.id'));
      expect(r.details.join('\n'), contains('body.name'));
    });

    test('an undocumented status fails', () {
      final r = run(_json({}, status: 500));
      expect(r.pass, isFalse);
      expect(r.message, contains('status 500 is not documented'));
    });

    test('a request no operation matches fails, never passes', () {
      final r = run(_json({}), url: 'https://api.test/v1/owners');
      expect(r.pass, isFalse);
      expect(r.skipped, isFalse);
      expect(r.message, contains('no path in the document matches'));
      expect(
        run(_json({}), method: 'DELETE').message,
        contains('DELETE is not documented for /pets/{id}'),
      );
    });

    test('without a spec it is skipped with the reason', () {
      final r = run(
        _json({}),
        with_: const ContractSpec.missing('No OpenAPI spec: pass --openapi.'),
      );
      expect(r.skipped, isTrue);
      expect(r.pass, isTrue);
      expect(r.message, 'No OpenAPI spec: pass --openapi.');
      // Nobody looked one up at all.
      final none = evaluateAssertions(
        RequestModel(assertions: [check]),
        _json({}),
      ).single;
      expect(none.skipped, isTrue);
    });

    test('shows the first 10 problems and counts the rest', () {
      final r = run(
        _json([
          for (var i = 0; i < 30; i++) {'id': 'x'},
        ]),
        url: 'https://api.test/v1/pets',
      );
      expect(r.pass, isFalse);
      expect(r.details, hasLength(10));
      expect(r.moreDetails, 50);
      expect(r.message, '60 problems with GET /pets');
    });

    test('"every response" adds the check once', () {
      final res = _json(
        {'id': 7, 'name': 'Rex'},
        headers: {
          'X-Rate-Limit': ['1'],
        },
      );
      final added = evaluateAssertions(
        RequestModel(
          assertions: [
            AssertionModel(kind: AssertKind.statusEquals, expected: '200'),
          ],
        ),
        res,
        context: CheckContext(
          url: 'https://api.test/v1/pets/7',
          spec: spec,
          checkEveryResponse: true,
        ),
      );
      expect(added.map((a) => a.assertion.kind), [
        AssertKind.statusEquals,
        AssertKind.matchesSpec,
      ]);
      expect(added.every((a) => a.pass), isTrue);
      final own = evaluateAssertions(
        RequestModel(assertions: [check]),
        res,
        context: CheckContext(
          url: 'https://api.test/v1/pets/7',
          spec: spec,
          checkEveryResponse: true,
        ),
      );
      expect(own, hasLength(1));
    });

    test('a JSON body decoded for another check is checked the same', () {
      final res = _json(
        {'id': 7, 'name': 'Rex'},
        headers: {
          'X-Rate-Limit': ['1'],
        },
      );
      final out = evaluateAssertions(
        RequestModel(
          assertions: [
            AssertionModel(kind: AssertKind.jsonExists, target: 'id'),
            check,
          ],
        ),
        res,
        context: CheckContext(url: 'https://api.test/v1/pets/7', spec: spec),
      );
      expect(out.every((a) => a.pass), isTrue);
    });
  });

  group('SpecStore', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('aw_spec_'));
    tearDown(() => deleteTempDir(dir));

    CollectionModel imported(String sha) {
      final c = CollectionModel(name: 'Pets');
      stampOpenApiSource(c, fileName: '/home/me/petstore.yaml', sha256: sha);
      return c;
    }

    test('keeps a copy of an imported spec by its hash', () async {
      final store = MemoryStore();
      final specs = SpecStore(store);
      final sha = 'a' * 64;
      final c = imported(sha);

      final before = await specs.forCollection(c);
      expect(before.contract, isNull);
      expect(before.reason, contains('petstore.yaml'));
      expect(before.reason, contains('not stored on this device'));

      await specs.keep(sha, OpenApiContract.parse(petstore).doc);
      expect(store.docs.keys, [SpecStore.copyName(sha)]);
      final after = await SpecStore(store).forCollection(c);
      expect(after.contract, isNotNull);
      expect(after.source, 'petstore.yaml');
      expect(after.chosenFile, isFalse);
    });

    test('the copy is an owner-only file in the data folder', () async {
      final storage = Storage(overrideDir: dir);
      final sha = 'b' * 64;
      await SpecStore(storage).keep(sha, {'openapi': '3.1.0', 'paths': {}});
      await storage.flush();
      final f = File(p.join(dir.path, 'apiworkbench', SpecStore.copyName(sha)));
      expect(f.existsSync(), isTrue);
      if (!Platform.isWindows) {
        expect(f.statSync().mode & 0x1FF, 0x180);
      }
    });

    test('refuses a hash that is not one', () async {
      final store = MemoryStore();
      await SpecStore(store).keep('../../etc/x', {'openapi': '3.1.0'});
      await SpecStore(store).keep('A' * 64, {'openapi': '3.1.0'});
      expect(store.docs, isEmpty);
      final c = imported('../evil');
      final r = await SpecStore(store).forCollection(c);
      expect(r.contract, isNull);
    });

    test('a chosen spec file serves a collection without one', () async {
      final store = MemoryStore();
      final specs = SpecStore(store);
      final c = CollectionModel(name: 'Hand made');
      final none = await specs.forCollection(c);
      expect(none.reason, contains('Choose a spec'));

      final file = File(p.join(dir.path, 'pets.yaml'))
        ..writeAsStringSync(petstore);
      await specs.chooseFile(c.id, file.path);
      final got = await SpecStore(store).forCollection(c);
      expect(got.contract, isNotNull);
      expect(got.source, 'pets.yaml');
      expect(got.chosenFile, isTrue);
      // The path is kept on this device, not in the collection.
      expect(jsonEncode(c.toJson()), isNot(contains('pets.yaml')));
      expect(await specs.chosenFile(c.id), file.path);

      file.deleteSync();
      final gone = await specs.forCollection(c);
      expect(gone.contract, isNull);
      expect(gone.reason, contains('cannot be read any more'));

      await specs.chooseFile(c.id, null);
      expect(await specs.chosenFile(c.id), isNull);
    });

    test('a request outside a collection has no spec', () async {
      final r = await SpecStore(MemoryStore()).forCollection(null);
      expect(r.contract, isNull);
      expect(r.reason, contains('not saved in a collection'));
    });
  });
}
