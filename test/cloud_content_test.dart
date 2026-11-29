import 'dart:convert';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/cloud/cloud_content.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/secret_fixtures.dart';

/// A collection with every kind of credential the app keeps, plus a few
/// only sync has to think about: gRPC metadata, a saved response's
/// Set-Cookie, a live OAuth id token, and fields that only name a variable.
CollectionModel richCollection() {
  final c = secretCollection();
  c.requests.add(
    RequestModel(
      id: 'req-grpc',
      name: 'Orders RPC',
      kind: RequestKind.grpc,
      url: 'grpc://orders.example.com',
      protocolConfig: {
        'metadata': [
          {'k': 'authorization', 'v': 'Bearer grpc-meta-0018', 'e': true},
          {'k': 'x-tenant', 'v': 'tenant-public', 'e': true},
        ],
      },
    ),
  );
  c.requests.add(
    RequestModel(
      id: 'req-ref',
      name: 'Uses variables',
      url: 'https://api.example.com/me',
      bearerToken: '{{token}}',
      authType: AuthType.bearer,
      headers: [KV(key: 'X-Api-Key', value: '{{apiKey}}')],
      examples: [
        ResponseExample(
          id: 'ex-2',
          headers: [
            KV(key: 'Set-Cookie', value: 'sid=set-cookie-0019; HttpOnly'),
            KV(key: 'Content-Type', value: 'application/json'),
          ],
          body: '{"ok":true}',
        ),
      ],
    ),
  );
  c.requests.first.auth.params['id_token'] = 'oauth-id-token-0020';
  return c;
}

const extraSecrets = [
  'grpc-meta-0018',
  'set-cookie-0019',
  'oauth-id-token-0020',
];

void expectNoSecrets(Object? content) {
  final text = jsonEncode(content);
  for (final s in [...fixtureSecrets, ...extraSecrets]) {
    expect(text, isNot(contains(s)), reason: '$s was uploaded');
  }
}

void main() {
  group('uploaded content', () {
    test('a collection carries no credential of any kind', () {
      final content = collectionForCloud(richCollection());
      expectNoSecrets(content);
      final text = jsonEncode(content);
      for (final plain in [
        'https://api.example.com/orders',
        'keep-me-header',
        'plain-variable-value',
        'client-id-public',
        'tenant-public',
        'application/json',
      ]) {
        expect(text, contains(plain));
      }
    });

    test('fields that only name a variable stay, so it works elsewhere', () {
      final content = collectionForCloud(richCollection());
      final ref = (content['requests'] as List).cast<Map>().firstWhere(
        (r) => r['id'] == 'req-ref',
      );
      expect(ref['bearerToken'], '{{token}}');
      expect((ref['headers'] as List).single['v'], '{{apiKey}}');
    });

    test('current values, secret values and script trust stay here', () {
      final c = richCollection()
        ..untrusted = true
        ..variables.add(KV(key: 'page', value: '1', current: '7'));
      c.requests.first.untrustedScripts = true;
      final content = collectionForCloud(c);
      final vars = (content['variables'] as List).cast<Map>();
      expect(vars.any((v) => v.containsKey('c')), isFalse);
      expect(vars.firstWhere((v) => v['k'] == 'apiSecret')['v'], '');
      expect(vars.firstWhere((v) => v['k'] == 'page')['v'], '1');
      expect(content.containsKey('untrusted'), isFalse);
      expect(jsonEncode(content), isNot(contains('untrustedScripts')));
    });

    test('the live model is not changed by building the content', () {
      final c = richCollection();
      final before = jsonEncode(c.toJson());
      collectionForCloud(c);
      expect(jsonEncode(c.toJson()), before);
    });

    test('environments and globals carry no secret or current value', () {
      final env = environmentForCloud(secretEnvironment());
      final globals = globalsForCloud([
        ...secretGlobals(),
        KV(key: 'region', value: 'eu', current: 'us'),
      ]);
      expectNoSecrets(env);
      expectNoSecrets(globals);
      expect(jsonEncode(env), contains('proxy.example.com'));
      final g = (globals['variables'] as List).cast<Map>();
      expect(g.firstWhere((v) => v['k'] == 'region'), {
        'k': 'region',
        'v': 'eu',
        'e': true,
      });
    });
  });

  group('merging a copy from the cloud', () {
    test('local credentials survive an incoming update', () {
      final local = richCollection();
      // Another device renamed a request and added a header; its copy has
      // every credential blank, as every uploaded copy does.
      final incoming = collectionForCloud(local);
      final requests = (incoming['requests'] as List).cast<Map>();
      requests.first['name'] = 'List all orders';
      (requests.first['headers'] as List).add({'k': 'X-New', 'v': 'n'});

      final merged = collectionFromCloud(local.id, incoming, local: local);
      final r = merged.requests.first;
      expect(r.name, 'List all orders');
      expect(r.headers.map((h) => h.key), contains('X-New'));
      expect(merged.auth.bearerToken, 'col-bearer-0001');
      expect(
        merged.folders['Admin/Users']!.auth.basicPassword,
        'folder-pass-0002',
      );
      expect(r.auth.params['accessToken'], 'oauth-access-0003');
      expect(r.auth.params['refreshToken'], 'oauth-refresh-0004');
      expect(r.auth.params['clientSecret'], 'oauth-client-secret-0005');
      expect(r.auth.params['id_token'], 'oauth-id-token-0020');
      expect(
        r.headers.firstWhere((h) => h.key == 'Authorization').value,
        'Bearer hdr-bearer-0006',
      );
      expect(
        r.headers.firstWhere((h) => h.key == 'Cookie').value,
        'session=cookie-0017',
      );
      expect(
        r.examples.single.originalRequest!.apiKeyValue,
        'example-key-0008',
      );
      final mqtt = merged.requests.firstWhere((x) => x.id == 'req-2');
      expect(mqtt.basicPassword, 'basic-pass-0016');
      expect(mqtt.protocolConfig['password'], 'mqtt-pass-0007');
      final grpc = merged.requests.firstWhere((x) => x.id == 'req-grpc');
      expect(
        (grpc.protocolConfig['metadata'] as List).first['v'],
        'Bearer grpc-meta-0018',
      );
      final ref = merged.requests.firstWhere((x) => x.id == 'req-ref');
      expect(
        ref.examples.single.headers.first.value,
        'sid=set-cookie-0019; HttpOnly',
      );
      final secretVar = merged.variables.firstWhere(
        (v) => v.key == 'apiSecret',
      );
      expect(secretVar.value, 'colvar-initial-0009');
      expect(secretVar.current, 'colvar-current-0010');
    });

    test('a credential the other device filled in wins', () {
      final local = secretCollection();
      final incoming = collectionForCloud(local);
      incoming['auth'] = {
        ...(incoming['auth'] as Map<String, dynamic>),
        'bearerToken': '{{newToken}}',
      };
      final merged = collectionFromCloud(local.id, incoming, local: local);
      expect(merged.auth.bearerToken, '{{newToken}}');
    });

    test('environment and globals keep secret and current values', () {
      final env = secretEnvironment();
      final merged = environmentFromCloud(
        env.id,
        environmentForCloud(env),
        local: env,
      );
      final token = merged.variables.firstWhere((v) => v.key == 'token');
      expect(token.value, 'env-initial-0011');
      expect(token.current, 'env-current-0012');

      final globals = secretGlobals();
      final g = globalsFromCloud(globalsForCloud(globals), local: globals);
      expect(g.single.value, 'global-secret-0013');
    });

    test('scripts from the cloud wait for the person\'s yes', () {
      final local = CollectionModel(
        id: 'c1',
        name: 'Shop',
        requests: [RequestModel(id: 'r1', testScript: 'pm.test("a")')],
      );
      // Unchanged scripts keep the collection trusted.
      final same = collectionFromCloud(
        'c1',
        collectionForCloud(local),
        local: local,
      );
      expect(same.untrusted, isFalse);
      // A changed script does not run until allowed.
      final content = collectionForCloud(local);
      ((content['requests'] as List).first as Map)['testScript'] =
          'pm.sendRequest("https://elsewhere.example")';
      expect(
        collectionFromCloud('c1', content, local: local).untrusted,
        isTrue,
      );
      // A new collection with scripts starts untrusted; one without is
      // left alone, so the person's own first script does not ask.
      expect(collectionFromCloud('c2', content).untrusted, isTrue);
      expect(
        collectionFromCloud(
          'c3',
          collectionForCloud(CollectionModel(id: 'c3', name: 'Plain')),
        ).untrusted,
        isFalse,
      );
      // The sender cannot mark it trusted.
      content['untrusted'] = false;
      expect(collectionFromCloud('c2', content).untrusted, isTrue);
    });
  });

  group('conflict copies', () {
    test('a collection copy is renamed and gets its own request ids', () {
      final c = secretCollection();
      final copy = collectionCopyContent(collectionForCloud(c), 'copy-1');
      expect(copy['id'], 'copy-1');
      expect(copy['name'], 'Orders (conflict)');
      final ids = [
        for (final r in (copy['requests'] as List).cast<Map>()) r['id'],
      ];
      expect(ids, isNot(contains('req-1')));
      expect(ids.first, copiedRequestId('copy-1', 'req-1'));
      // The same conflict always lands on the same ids.
      expect(copiedRequestId('copy-1', 'req-1'), ids.first);
    });

    test('the copy takes the original\'s credentials when written', () {
      final c = secretCollection();
      final content = collectionCopyContent(collectionForCloud(c), 'copy-1');
      final written = collectionFromCloud(
        'copy-1',
        content,
        local: collectionAsCopy(c, 'copy-1'),
      );
      expect(written.name, 'Orders (conflict)');
      expect(written.auth.bearerToken, 'col-bearer-0001');
      expect(
        written.requests.first.auth.params['accessToken'],
        'oauth-access-0003',
      );
    });

    test('globals merge: every name kept, this device winning a clash', () {
      final merged = mergeGlobalsContent(
        {
          'variables': [
            {'k': 'a', 'v': 'mine'},
            {'k': 'b', 'v': 'mine'},
          ],
        },
        {
          'variables': [
            {'k': 'b', 'v': 'theirs'},
            {'k': 'c', 'v': 'theirs'},
          ],
        },
      );
      expect(merged['variables'], [
        {'k': 'a', 'v': 'mine'},
        {'k': 'b', 'v': 'mine'},
        {'k': 'c', 'v': 'theirs'},
      ]);
    });
  });
}
