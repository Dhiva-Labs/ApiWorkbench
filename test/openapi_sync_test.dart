import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/json_store.dart';
import 'package:api_workbench/services/openapi_import.dart';
import 'package:api_workbench/services/openapi_sync.dart';
import 'package:api_workbench/services/version_history.dart';
import 'package:flutter_test/flutter_test.dart';

CollectionModel importText(String text) =>
    importOpenApi(text).collections.single;

RequestModel named(CollectionModel c, String name) =>
    c.requests.firstWhere((r) => r.name == name, orElse: () => fail(name));

const v1 = '''
openapi: 3.1.0
info: {title: Shop, version: "1"}
servers: [{url: https://api.shop.test}]
security: [{bearer: []}]
tags: [{name: pets, description: Pets}]
paths:
  /pets:
    get:
      tags: [pets]
      operationId: listPets
      parameters:
        - {name: limit, in: query, schema: {type: integer, default: 10}}
      responses: {"200": {description: ok}}
    post:
      tags: [pets]
      operationId: createPet
      requestBody:
        content:
          application/json:
            example: {name: Rex}
      responses: {"201": {description: created}}
  /pets/{id}:
    get:
      tags: [pets]
      operationId: getPet
      parameters:
        - {name: id, in: path, required: true, schema: {type: integer}, example: 1}
      responses: {"200": {description: ok}}
    delete:
      tags: [pets]
      operationId: deletePet
      parameters:
        - {name: id, in: path, required: true, schema: {type: integer}}
      responses: {"204": {description: gone}}
  /stores:
    get:
      tags: [pets]
      operationId: listStores
      responses: {"200": {description: ok}}
  /owners:
    get:
      operationId: listOwners
      responses: {"200": {description: ok}}
  /legacy:
    get:
      operationId: legacy
      responses: {"200": {description: ok}}
components:
  securitySchemes:
    bearer: {type: http, scheme: bearer}
''';

/// v1 with: listPets changed (new param), createPet changed (new body),
/// the path parameter of /pets/{id} renamed and getPet's description
/// changed,
/// listStores moved to another tag, legacy removed, and orders and a
/// webhook added.
const v2 = '''
openapi: 3.1.0
info: {title: Shop, version: "2"}
servers:
  - url: https://{region}.shop.test
    variables: {region: {default: eu}}
security: [{bearer: []}]
tags: [{name: pets, description: Pets}, {name: stores, description: Stores}]
paths:
  /pets:
    get:
      tags: [pets]
      operationId: listPets
      parameters:
        - {name: limit, in: query, schema: {type: integer, default: 10}}
        - {name: sort, in: query, schema: {type: string, default: name}}
      responses: {"200": {description: ok}}
    post:
      tags: [pets]
      operationId: createPet
      requestBody:
        content:
          application/json:
            example: {name: Rex, tag: dog}
      responses: {"201": {description: created}}
  /pets/{petId}:
    get:
      tags: [pets]
      operationId: getPet
      description: One pet.
      parameters:
        - {name: petId, in: path, required: true, schema: {type: integer}, example: 1}
      responses: {"200": {description: ok}}
    delete:
      tags: [pets]
      operationId: deletePet
      parameters:
        - {name: id, in: path, required: true, schema: {type: integer}}
      responses: {"204": {description: gone}}
  /stores:
    get:
      tags: [stores]
      operationId: listStores
      responses: {"200": {description: ok}}
  /owners:
    get:
      operationId: listOwners
      responses: {"200": {description: ok}}
  /orders:
    post:
      tags: [orders]
      operationId: createOrder
      responses: {"201": {description: ok}}
webhooks:
  orderShipped:
    post:
      requestBody:
        content:
          application/json:
            example: {order: 1}
      responses: {"200": {description: ok}}
components:
  securitySchemes:
    bearer: {type: http, scheme: bearer}
''';

void main() {
  group('what an import records', () {
    test('each request with its operation and a hash of it', () {
      final c = importText(v1);
      final s = OpenApiSource.of(c)!;
      expect(s.format, 'OpenAPI 3.1');
      expect(s.requests.length, c.requests.length);
      final ops = {for (final r in c.requests) r.name: s.requests[r.id]!.op};
      expect(ops['listPets'], 'GET /pets');
      expect(ops['getPet'], 'GET /pets/{}');
      expect(ops['deletePet'], 'DELETE /pets/{}');
      expect(s.requests[named(c, 'listPets').id]!.folder, 'pets');
      for (final r in c.requests) {
        expect(s.requests[r.id]!.hash, openApiRequestHash(r));
      }
    });

    test('importing the same document twice gives the same hashes', () {
      for (final text in [v1, v2]) {
        Map<String, String> hashes() {
          final c = importText(text);
          final s = OpenApiSource.of(c)!;
          return {for (final e in s.requests.values) e.op: e.hash};
        }

        expect(hashes(), hashes());
      }
    });

    test('webhooks have their own operation keys', () {
      final c = importText('''
{"openapi": "3.1.0", "info": {"title": "T", "version": "1"},
 "webhooks": {"ping": {"post": {"responses": {}}}}}
''');
      expect(
        OpenApiSource.of(c)!.requests.values.single.op,
        'WEBHOOK ping POST',
      );
    });

    test('survives saving and loading, and old data has none', () {
      final c = importText(v1);
      stampOpenApiSource(
        c,
        url: Uri.parse('https://user:secret@specs.test:8443/api.yaml?v=2'),
        sha256: 'abc',
        at: DateTime.utc(2026, 1, 2),
      );
      final back = CollectionModel.fromJson(
        jsonDecode(jsonEncode(c.toJson())) as Map<String, dynamic>,
      );
      final s = OpenApiSource.of(back)!;
      expect(s.url, 'https://specs.test:8443/api.yaml?v=2');
      expect(jsonEncode(back.toJson()), isNot(contains('secret')));
      expect(s.fileName, isEmpty);
      expect(s.sha256, 'abc');
      expect(s.importedAt, DateTime.utc(2026, 1, 2));
      expect(s.requests.length, c.requests.length);

      final old = CollectionModel.fromJson({'id': 'x', 'name': 'Old'});
      expect(old.openApiSource, isNull);
      expect(old.toJson().containsKey('openApiSource'), isFalse);
      expect(OpenApiSource.of(old), isNull);
    });

    test('odd values are tolerated, not fatal', () {
      expect(
        CollectionModel.fromJson({
          'name': 'X',
          'openApiSource': 'not a map',
        }).openApiSource,
        isNull,
      );
      final c = CollectionModel.fromJson({
        'name': 'X',
        'openApiSource': {
          'url': 7,
          'importedAt': 'yesterday',
          'requests': {
            'a': {'op': 'GET /a', 'hash': 'h'},
            'b': 'junk',
            'c': {'op': 3},
          },
        },
      });
      final s = OpenApiSource.of(c)!;
      expect(s.url, isEmpty);
      expect(s.importedAt, isNull);
      expect(s.requests.keys, ['a']);
    });

    test('credentials in the query are not kept', () {
      expect(
        sourceUrlToKeep(
          Uri.parse(
            'https://git.test/api/raw?ref=main&private_token=glpat-1&'
            'api_key=k&X-Amz-Signature=abc&file=openapi.yaml',
          ),
        ),
        'https://git.test/api/raw?ref=main&file=openapi.yaml',
      );
      expect(
        sourceUrlToKeep(Uri.parse('http://h.test:8080/a.yaml?token=x')),
        'http://h.test:8080/a.yaml',
      );
      // A name that cannot be decoded (%FF is not UTF-8) is kept as it is.
      expect(
        sourceUrlToKeep(Uri.parse('https://h.test/a.yaml?%FF=1&token=x&v=2')),
        'https://h.test/a.yaml?%FF=1&v=2',
      );
    });

    test('a file keeps its name only, never its folder', () {
      final c = importText(v1);
      stampOpenApiSource(c, fileName: '/home/someone/specs/shop.yaml');
      expect(OpenApiSource.of(c)!.fileName, 'shop.yaml');
      stampOpenApiSource(c, fileName: r'C:\Users\someone\shop.yaml');
      expect(OpenApiSource.of(c)!.fileName, 'shop.yaml');
    });
  });

  group('sync plan', () {
    late CollectionModel c;
    setUp(() {
      c = importText(v1);
      c.variables.firstWhere((v) => v.key == 'baseUrl').value =
          'http://localhost:8080';
    });

    test('nothing to do when the document is the same', () {
      final plan = planOpenApiSync(c, importText(v1));
      expect(plan.isEmpty, isTrue);
      expect(plan.items, isEmpty);
      expect(plan.unchanged, c.requests.length);
      expect(plan.summary, 'No changes');
    });

    test('added, changed, moved and removed operations', () {
      final plan = planOpenApiSync(c, importText(v2));
      expect(plan.added.map((i) => i.op), [
        'POST /orders',
        'WEBHOOK orderShipped POST',
      ]);
      expect(plan.updated.map((i) => i.name), [
        'listPets',
        'createPet',
        'getPet',
        // Its URL has the renamed path parameter too.
        'deletePet',
        'listStores',
      ]);
      expect(plan.removed.map((i) => i.name), ['legacy']);
      expect(plan.editedLocally, isEmpty);
      // listOwners did not change.
      expect(plan.unchanged, 1);
      final list = plan.updated.first;
      expect(
        list.changes.map((ch) => ch.field),
        contains('Query params'),
        reason: 'the preview shows what changes',
      );
      expect(plan.summary, contains('2 operations added'));
    });

    test('apply keeps ids, adds, updates and moves removed ones', () {
      final ids = {for (final r in c.requests) r.name: r.id};
      final count = c.requests.length;
      final plan = planOpenApiSync(c, importText(v2));
      final result = applyOpenApiSync(c, plan);
      expect(result.added, 2);
      expect(result.updated, 5);
      expect(result.removed, 1);
      expect(result.kept, 0);
      expect(c.requests.length, count + 2, reason: 'nothing deleted');

      final list = named(c, 'listPets');
      expect(list.id, ids['listPets']);
      expect(list.params.map((p) => p.key), ['limit', 'sort']);
      expect(jsonDecode(named(c, 'createPet').body), {
        'name': 'Rex',
        'tag': 'dog',
      });
      final get = named(c, 'getPet');
      expect(get.id, ids['getPet']);
      expect(get.url, '{{baseUrl}}/pets/:petId');
      expect(get.description, 'One pet.');
      expect(named(c, 'listStores').folder, 'stores');
      expect(named(c, 'legacy').folder, removedFromSpecFolder);
      expect(c.folders[removedFromSpecFolder]!.description, isNotEmpty);
      final order = named(c, 'createOrder');
      expect(order.folder, 'orders');

      // The user's base URL stays; the webhook's variable is added.
      expect(
        c.variables.firstWhere((v) => v.key == 'baseUrl').value,
        'http://localhost:8080',
      );
      expect(c.variables.map((v) => v.key), contains('webhookUrl'));
      expect(result.variables, 1);
      expect(named(c, 'orderShipped').folder, 'Webhooks');
      expect(c.folders['Webhooks']!.description, isNotEmpty);
      expect(c.folders['stores']!.description, 'Stores');

      // Synced again with the same document: nothing left to do, and the
      // removed request is no longer tracked.
      final again = planOpenApiSync(c, importText(v2));
      expect(again.items, isEmpty);
      final s = OpenApiSource.of(c)!;
      expect(s.requests.containsKey(ids['legacy']), isFalse);
      expect(s.requests[order.id]!.op, 'POST /orders');
    });

    test('edited requests are kept and flagged', () {
      final list = named(c, 'listPets');
      list.params.first.value = '50';
      final plan = planOpenApiSync(c, importText(v2));
      expect(plan.editedLocally.map((i) => i.name), ['listPets']);
      expect(plan.updated.map((i) => i.name), isNot(contains('listPets')));
      expect(plan.summary, contains('1 edited here kept'));

      final result = applyOpenApiSync(c, plan);
      expect(result.kept, 1);
      expect(list.params.map((p) => '${p.key}=${p.value}'), ['limit=50']);
      // Still flagged on the next sync.
      expect(
        planOpenApiSync(c, importText(v2)).editedLocally.map((i) => i.name),
        ['listPets'],
      );
    });

    test('an edited request is replaced only when asked to', () {
      final list = named(c, 'listPets');
      list.params.first.value = '50';
      list.testScript = 'pm.test("ok", () => {});';
      list.assertions.add(AssertionModel());
      final plan = planOpenApiSync(c, importText(v2));
      applyOpenApiSync(c, plan, replaceEdited: {'GET /pets'});
      expect(list.params.map((p) => '${p.key}=${p.value}'), [
        'limit=10',
        'sort=name',
      ]);
      // What the import does not own stays.
      expect(list.testScript, isNotEmpty);
      expect(list.assertions, hasLength(1));
      expect(planOpenApiSync(c, importText(v2)).items, isEmpty);
    });

    test('tests, scripts and a new folder are not edits', () {
      final list = named(c, 'listPets');
      list.assertions.add(AssertionModel());
      list.preRequestScript = 'console.log(1)';
      list.folder = 'Mine';
      final plan = planOpenApiSync(c, importText(v2));
      expect(plan.updated.map((i) => i.name), contains('listPets'));
      applyOpenApiSync(c, plan);
      expect(list.params.map((p) => p.key), ['limit', 'sort']);
      expect(list.folder, 'Mine', reason: 'the user moved it');
      expect(list.assertions, hasLength(1));
    });

    test('a tag change alone moves an edited request, keeping the edit', () {
      final stores = named(c, 'listStores');
      stores.headers.add(KV(key: 'X-Mine', value: '1'));
      final plan = planOpenApiSync(c, importText(v2));
      final item = plan.items.firstWhere((i) => i.name == 'listStores');
      expect(item.kind, OpenApiSyncKind.updated);
      expect(item.contentChanged, isFalse);
      expect(item.changes, isEmpty, reason: 'not the user\'s own edits');
      applyOpenApiSync(c, plan);
      expect(stores.folder, 'stores');
      expect(stores.headers.map((h) => h.key), ['X-Mine']);
      // Still an edit the next time the content changes.
      final again = planOpenApiSync(
        c,
        importText(
          v2.replaceFirst(
            '      operationId: listStores\n',
            '      operationId: listStores\n      description: Changed.\n',
          ),
        ),
      );
      expect(
        again.items.singleWhere((i) => i.name == 'listStores').kind,
        OpenApiSyncKind.editedLocally,
      );
    });

    test('a request open with unsaved changes counts as edited', () {
      final id = named(c, 'createPet').id;
      final plan = planOpenApiSync(c, importText(v2), editedElsewhere: {id});
      expect(plan.editedLocally.map((i) => i.name), ['createPet']);
    });

    test('a request deleted here stays deleted', () {
      c.requests.remove(named(c, 'listPets'));
      final plan = planOpenApiSync(c, importText(v2));
      expect(plan.keptDeleted, ['GET /pets']);
      expect(plan.added.map((i) => i.op), isNot(contains('GET /pets')));
      applyOpenApiSync(c, plan);
      expect(c.requests.where((r) => r.name == 'listPets'), isEmpty);
    });

    test('auth secrets stay when an update keeps the auth type', () {
      final spec = v1
          .replaceFirst(
            '      operationId: listOwners\n',
            '      operationId: listOwners\n'
                '      security: [{key: []}]\n',
          )
          .replaceFirst(
            '    bearer: {type: http, scheme: bearer}',
            '    bearer: {type: http, scheme: bearer}\n'
                '    key: {type: apiKey, in: header, name: X-Key}',
          );
      final mine = importText(spec);
      final owners = named(mine, 'listOwners');
      expect(owners.auth.type, AuthType.apiKey);
      // Not an edit: secrets are not part of the hash.
      owners.auth.apiKeyValue = 'k-123';
      final changed = spec.replaceFirst(
        '      operationId: listOwners\n',
        '      operationId: listOwners\n      description: Everyone.\n',
      );
      final plan = planOpenApiSync(mine, importText(changed));
      expect(plan.updated.map((i) => i.name), ['listOwners']);
      applyOpenApiSync(mine, plan);
      expect(owners.description, 'Everyone.');
      expect(owners.auth.apiKeyValue, 'k-123');
    });

    test('the collection auth and scripts are never touched', () {
      c.auth = AuthConfig(type: AuthType.basic, basicUser: 'me');
      c.preRequestScript = 'x';
      applyOpenApiSync(c, planOpenApiSync(c, importText(v2)));
      expect(c.auth.type, AuthType.basic);
      expect(c.auth.basicUser, 'me');
      expect(c.preRequestScript, 'x');
    });

    test('the new source replaces the old one', () {
      stampOpenApiSource(c, fileName: 'v1.yaml', sha256: 'one');
      final fresh = importText(v2);
      final plan = planOpenApiSync(c, fresh);
      applyOpenApiSync(
        c,
        plan,
        source: OpenApiSource(
          url: 'https://specs.test/v2.yaml',
          sha256: 'two',
          importedAt: DateTime.utc(2026, 2, 1),
        ),
      );
      final s = OpenApiSource.of(c)!;
      expect(s.url, 'https://specs.test/v2.yaml');
      expect(s.sha256, 'two');
      expect(s.format, 'OpenAPI 3.1');
      expect(s.requests.length, c.requests.length - 1, reason: 'legacy');
      expect(s.requests.values.map((r) => r.op), contains('POST /orders'));
    });

    test('undoing from Version history brings back the old source', () async {
      final history = CollectionHistory();
      final first = planOpenApiSync(c, importText(v2));
      await applyOpenApiSyncWithHistory(history, c, first);
      final restored = (await history.snapshots(c.id)).single.toCollection();
      final s = OpenApiSource.of(restored)!;
      expect(s.requests.values.map((r) => r.op), contains('GET /legacy'));
      final again = planOpenApiSync(restored, importText(v2));
      expect(again.summary, first.summary);
      expect(again.items.map((i) => i.op), first.items.map((i) => i.op));
    });

    test('nothing changes when the version cannot be saved', () async {
      final history = CollectionHistory(_FullDisk());
      final before = jsonEncode(c.toJson());
      await expectLater(
        applyOpenApiSyncWithHistory(
          history,
          c,
          planOpenApiSync(c, importText(v2)),
        ),
        throwsA(isA<OpenApiSyncException>()),
      );
      expect(jsonEncode(c.toJson()), before);
    });

    test('a version is saved before the sync is applied', () async {
      final history = CollectionHistory();
      final before = jsonEncode(c.toJson());
      await applyOpenApiSyncWithHistory(
        history,
        c,
        planOpenApiSync(c, importText(v2)),
      );
      final snaps = await history.snapshots(c.id);
      expect(snaps, hasLength(1));
      final restored = snaps.single.toCollection();
      expect(
        restored.requests.map((r) => r.name),
        (CollectionModel.fromJson(
          jsonDecode(before) as Map<String, dynamic>,
        )).requests.map((r) => r.name),
      );
      expect(restored.requests.any((r) => r.name == 'createOrder'), isFalse);
      expect(c.requests.any((r) => r.name == 'createOrder'), isTrue);
    });
  });
}

/// A store whose writes fail, like a full disk.
class _FullDisk implements JsonStore {
  @override
  Future<Object?> readJson(String name) async => null;

  @override
  Future<void> writeJson(String name, Object data) async =>
      throw const FileSystemException('No space left on device');
}
