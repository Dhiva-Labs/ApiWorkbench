import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/openapi_fetch.dart';
import 'package:api_workbench/services/openapi_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/temp_dir.dart';

/// A 127.0.0.1 server answering from [routes]; it records every request.
class Site {
  Site._(this.server);

  final HttpServer server;
  final routes = <String, FutureOr<void> Function(HttpRequest)>{};
  final seen = <HttpRequest>[];

  static Future<Site> start() async {
    final s = Site._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s.server.listen((req) async {
      s.seen.add(req);
      final route = s.routes[req.uri.path];
      if (route == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      await route(req);
    });
    return s;
  }

  Uri url(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');

  void text(String path, String body, {String type = 'application/yaml'}) {
    routes[path] = (req) async {
      req.response.headers.contentType = ContentType.parse(type);
      req.response.write(body);
      await req.response.close();
    };
  }

  void redirect(String path, Uri to, {int status = 302}) {
    routes[path] = (req) async {
      req.response.statusCode = status;
      req.response.headers.set('location', '$to');
      await req.response.close();
    };
  }

  int hits(String path) => seen.where((r) => r.uri.path == path).length;

  Future<void> close() => server.close(force: true);
}

const petSpec = '''
openapi: 3.0.3
info: {title: Pets, version: "1"}
paths:
  /pets:
    post:
      operationId: addPet
      requestBody:
        content:
          application/json:
            schema: {\$ref: "schemas/pet.yaml#/Pet"}
      responses:
        "400":
          description: bad
          content:
            application/json:
              schema: {\$ref: "../common/errors.yaml#/Error"}
              example: {code: 400}
''';

const petSchema = '''
Pet:
  type: object
  properties:
    name: {type: string, example: Rex}
    owner: {\$ref: "#/Owner"}
Owner:
  type: object
  properties:
    email: {type: string, format: email}
''';

const errorSchema = '''
Error:
  type: object
  properties:
    code: {type: integer}
''';

Map<String, dynamic> bodyOf(SpecBundle b) {
  final c = importOpenApiBundle(b).collections.single;
  return jsonDecode(c.requests.single.body) as Map<String, dynamic>;
}

void main() {
  group('import from a URL', () {
    late Site a;
    late Site b;
    setUp(() async {
      a = await Site.start();
      b = await Site.start();
    });
    tearDown(() async {
      await a.close();
      await b.close();
    });

    test('a JSON document, recorded as the collection source', () async {
      a.text(
        '/openapi.json',
        '{"openapi": "3.1.0", "info": {"title": "T", "version": "1"},'
            '"paths": {"/a": {"get": {"responses": {}}}}}',
        type: 'application/json',
      );
      final bundle = await loadOpenApiFromUrl(a.url('/openapi.json'));
      expect(bundle.files, 0);
      expect(bundle.notes, isEmpty);
      final at = DateTime.utc(2026, 3, 4);
      final c = importOpenApiBundle(bundle, at: at).collections.single;
      final s = OpenApiSource.of(c)!;
      expect(s.url, '${a.url('/openapi.json')}');
      expect(s.fileName, isEmpty);
      expect(s.sha256, bundle.sha256);
      expect(s.sha256, hasLength(64));
      expect(s.importedAt, at);
      expect(s.requests, hasLength(1));
    });

    test('only http and https, without credentials in the address', () {
      for (final bad in [
        'file:///etc/passwd',
        'ftp://127.0.0.1/x.yaml',
        'data:,openapi',
        'http://user:pw@127.0.0.1/x.yaml',
      ]) {
        expect(
          () => loadOpenApiFromUrl(Uri.parse(bad)),
          throwsA(isA<SpecFetchException>()),
          reason: bad,
        );
      }
    });

    test('an error status is reported', () async {
      await expectLater(
        loadOpenApiFromUrl(a.url('/missing.yaml')),
        throwsA(
          isA<SpecFetchException>().having(
            (e) => e.message,
            'message',
            contains('404 Not Found'),
          ),
        ),
      );
    });

    test('text that is not a spec is a format error', () async {
      a.text('/page', '<html>hello</html>', type: 'text/html');
      await expectLater(
        loadOpenApiFromUrl(a.url('/page')).then(importOpenApiBundle),
        throwsFormatException,
      );
    });

    test('a document over the size limit is refused', () async {
      const limits = SpecLimits(maxBytes: 1000);
      a.text('/big.yaml', 'x' * 5000);
      // No Content-Length: the limit applies while reading.
      a.routes['/stream.yaml'] = (req) async {
        req.response.bufferOutput = false;
        for (var i = 0; i < 50; i++) {
          req.response.write('y' * 100);
          await req.response.flush();
        }
        await req.response.close();
      };
      for (final path in ['/big.yaml', '/stream.yaml']) {
        await expectLater(
          loadOpenApiFromUrl(a.url(path), limits: limits),
          throwsA(
            isA<SpecFetchException>().having(
              (e) => e.message,
              'message',
              contains('larger than 1 KB'),
            ),
          ),
          reason: path,
        );
      }
    });

    test('a server that never answers times out', () async {
      final never = Completer<void>();
      a.routes['/slow.yaml'] = (req) => never.future;
      final watch = Stopwatch()..start();
      await expectLater(
        loadOpenApiFromUrl(
          a.url('/slow.yaml'),
          limits: const SpecLimits(timeout: Duration(milliseconds: 300)),
        ),
        throwsA(
          isA<SpecFetchException>().having(
            (e) => e.message,
            'message',
            contains('did not answer'),
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('a body that stops coming times out too', () async {
      a.routes['/trickle.yaml'] = (req) async {
        req.response.bufferOutput = false;
        req.response.write('openapi: 3.0.3\n');
        await req.response.flush();
        await Completer<void>().future;
      };
      await expectLater(
        loadOpenApiFromUrl(
          a.url('/trickle.yaml'),
          limits: const SpecLimits(timeout: Duration(milliseconds: 300)),
        ),
        throwsA(isA<SpecFetchException>()),
      );
    });

    test('redirects are followed up to the limit', () async {
      a.text('/final.yaml', petSpec.replaceAll(RegExp(r'\{\$ref.*\}'), '{}'));
      a.redirect('/r1', a.url('/r2'));
      a.redirect('/r2', a.url('/final.yaml'));
      final ok = await loadOpenApiFromUrl(a.url('/r1'));
      expect(ok.document, isA<Map>());
      // The address asked for is what a sync fetches again.
      expect(ok.url, a.url('/r1'));

      a.redirect('/loop', a.url('/loop'));
      await expectLater(
        loadOpenApiFromUrl(
          a.url('/loop'),
          limits: const SpecLimits(maxRedirects: 3),
        ),
        throwsA(
          isA<SpecFetchException>().having(
            (e) => e.message,
            'message',
            contains('more than 3 times'),
          ),
        ),
      );
      expect(a.hits('/loop'), 4);
    });

    test('a redirect to a non-web address is not followed', () async {
      a.redirect('/bad', Uri.parse('file:///etc/passwd'));
      await expectLater(
        loadOpenApiFromUrl(a.url('/bad')),
        throwsA(isA<SpecFetchException>()),
      );
    });

    test('credentials never follow a redirect to another origin', () async {
      b.text(
        '/spec.yaml',
        'openapi: 3.0.3\ninfo: {title: T, version: "1"}\n'
            'paths: {/a: {get: {responses: {}}}}\n',
      );
      a.redirect('/spec.yaml', b.url('/spec.yaml'));
      await loadOpenApiFromUrl(
        a.url('/spec.yaml'),
        headers: {'Authorization': 'Bearer s3cret', 'X-Api-Key': 'k'},
      );
      final first = a.seen.single;
      expect(first.headers.value('authorization'), 'Bearer s3cret');
      final second = b.seen.single;
      expect(second.headers.value('authorization'), isNull);
      expect(second.headers.value('x-api-key'), isNull);
    });

    test('credentials stay on a same-origin redirect', () async {
      a.text(
        '/b.yaml',
        'openapi: 3.0.3\ninfo: {title: T, version: "1"}\n'
            'paths: {/a: {get: {responses: {}}}}\n',
      );
      a.redirect('/a.yaml', a.url('/b.yaml'));
      await loadOpenApiFromUrl(
        a.url('/a.yaml'),
        headers: {'Authorization': 'Bearer s3cret'},
      );
      expect(a.seen.last.headers.value('authorization'), 'Bearer s3cret');
    });

    test('files on the same site are read and bundled', () async {
      a.text('/v1/spec/openapi.yaml', petSpec);
      a.text('/v1/spec/schemas/pet.yaml', petSchema);
      a.text('/v1/common/errors.yaml', errorSchema);
      final bundle = await loadOpenApiFromUrl(a.url('/v1/spec/openapi.yaml'));
      expect(bundle.files, 2);
      expect(bundle.notes, isEmpty);
      final doc = bundle.document as Map;
      expect((doc[bundleKey] as Map).keys, ['f1', 'f2']);
      expect(bodyOf(bundle), {
        'name': 'Rex',
        'owner': {'email': 'user@example.com'},
      });
      expect(hasExternalRefs(bundle.document), isFalse);
    });

    test('files on another site are not read, and listed', () async {
      final other = b.url('/pet.yaml');
      a.text(
        '/spec.yaml',
        petSpec
            .replaceFirst('schemas/pet.yaml', '$other')
            .replaceFirst(
              '../common/errors.yaml',
              '//127.0.0.1:${b.server.port}/errors.yaml',
            ),
      );
      b.text('/pet.yaml', petSchema);
      b.text('/errors.yaml', errorSchema);
      final bundle = await loadOpenApiFromUrl(a.url('/spec.yaml'));
      expect(b.seen, isEmpty, reason: 'nothing is fetched from another site');
      expect(bundle.files, 0);
      expect(bundle.notes.single, contains('2 references were not read'));
      expect(bundle.notes.single, contains('$other#/Pet (on another site'));
      final report = importOpenApiBundle(bundle);
      expect(report.collections.single.requests.single.body, isEmpty);
    });

    test('a referenced file may not redirect to another site', () async {
      a.text('/spec.yaml', petSpec);
      a.redirect('/schemas/pet.yaml', b.url('/pet.yaml'));
      b.text('/pet.yaml', petSchema);
      a.text('/common/errors.yaml', errorSchema);
      final bundle = await loadOpenApiFromUrl(a.url('/spec.yaml'));
      expect(b.seen, isEmpty);
      expect(bundle.notes.single, contains('redirects to another site'));
    });

    test('references inside examples are data, not fetched', () async {
      a.text('/spec.yaml', '''
openapi: 3.1.0
info: {title: T, version: "1"}
paths:
  /a:
    post:
      requestBody:
        content:
          application/json:
            example: {\$ref: "${b.url('/leak.yaml')}"}
            schema:
              type: object
              default: {\$ref: "${b.url('/leak2.yaml')}"}
              examples: [{\$ref: "${b.url('/leak3.yaml')}"}]
      responses: {}
''');
      final bundle = await loadOpenApiFromUrl(a.url('/spec.yaml'));
      expect(bundle.notes, isEmpty);
      expect(b.seen, isEmpty);
    });

    test('a cycle between files reads each once', () async {
      a.text('/root.yaml', '''
openapi: 3.0.3
info: {title: T, version: "1"}
paths:
  /a:
    post:
      requestBody:
        content:
          application/json:
            schema: {\$ref: "node.yaml#/Node"}
      responses: {}
components:
  schemas:
    Root: {type: object, properties: {node: {\$ref: "node.yaml#/Node"}}}
''');
      a.text('/node.yaml', '''
Node:
  type: object
  properties:
    name: {type: string}
    next: {\$ref: "#/Node"}
    root: {\$ref: "root.yaml#/components/schemas/Root"}
    leaf: {\$ref: "leaf.yaml#/Leaf"}
''');
      a.text('/leaf.yaml', '''
Leaf: {type: object, properties: {back: {\$ref: "node.yaml#/Node"}}}
''');
      final bundle = await loadOpenApiFromUrl(a.url('/root.yaml'));
      expect(a.hits('/root.yaml'), 1);
      expect(a.hits('/node.yaml'), 1);
      expect(a.hits('/leaf.yaml'), 1);
      final node = (bundle.document as Map)[bundleKey]['f1']['Node'];
      expect(node['properties']['next'][r'$ref'], '#/$bundleKey/f1/Node');
      expect(node['properties']['root'][r'$ref'], '#/components/schemas/Root');
      expect(node['properties']['leaf'][r'$ref'], '#/$bundleKey/f2/Leaf');
      expect(bodyOf(bundle)['name'], 'string');
    });

    test('the number of files is capped', () async {
      a.text('/spec.yaml', '''
openapi: 3.0.3
info: {title: T, version: "1"}
paths:
  /a:
    post:
      requestBody:
        content:
          application/json:
            schema:
              allOf:
                - {\$ref: "1.yaml"}
                - {\$ref: "2.yaml"}
                - {\$ref: "3.yaml"}
      responses: {}
''');
      for (final n in [1, 2, 3]) {
        a.text('/$n.yaml', 'type: object\nproperties: {p$n: {type: string}}');
      }
      final bundle = await loadOpenApiFromUrl(
        a.url('/spec.yaml'),
        limits: const SpecLimits(maxFiles: 2),
      );
      expect(bundle.files, 2);
      expect(a.hits('/3.yaml'), 0);
      expect(bundle.notes.single, contains('3.yaml (more than 2 files'));
    });

    test('the total size is capped', () async {
      final spec = '''
openapi: 3.0.3
info: {title: T, version: "1"}
paths:
  /a:
    post:
      requestBody:
        content:
          application/json:
            schema:
              allOf: [{\$ref: "1.yaml"}, {\$ref: "2.yaml"}]
      responses: {}
''';
      a.text('/spec.yaml', spec);
      final filler = 'type: object\ndescription: "${'z' * 600}"\n';
      a.text('/1.yaml', filler);
      a.text('/2.yaml', filler);
      final bundle = await loadOpenApiFromUrl(
        a.url('/spec.yaml'),
        limits: SpecLimits(maxTotalBytes: utf8.encode(spec).length + 1000),
      );
      expect(bundle.files, 1);
      expect(bundle.notes.single, contains('all files together would pass'));
    });

    test('the hash changes when a referenced file does', () async {
      a.text('/v1/spec/openapi.yaml', petSpec);
      a.text('/v1/spec/schemas/pet.yaml', petSchema);
      a.text('/v1/common/errors.yaml', errorSchema);
      final one = await loadOpenApiFromUrl(a.url('/v1/spec/openapi.yaml'));
      final same = await loadOpenApiFromUrl(a.url('/v1/spec/openapi.yaml'));
      a.text('/v1/common/errors.yaml', '$errorSchema    # changed\n');
      final two = await loadOpenApiFromUrl(a.url('/v1/spec/openapi.yaml'));
      expect(same.sha256, one.sha256);
      expect(two.sha256, isNot(one.sha256));
    });

    test('credentials do not go to referenced files after a move', () async {
      a.redirect('/spec.yaml', b.url('/spec/openapi.yaml'));
      b.text('/spec/openapi.yaml', petSpec);
      b.text('/spec/schemas/pet.yaml', petSchema);
      b.text('/common/errors.yaml', errorSchema);
      final bundle = await loadOpenApiFromUrl(
        a.url('/spec.yaml'),
        headers: {'Authorization': 'Bearer s3cret'},
      );
      expect(bundle.files, 2);
      expect(b.seen, hasLength(3));
      for (final r in b.seen) {
        expect(r.headers.value('authorization'), isNull, reason: r.uri.path);
      }
    });
  });

  group('import from a file', () {
    late Directory tmp;
    late Directory spec;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('aw-openapi-');
      spec = Directory(p.join(tmp.path, 'api'))..createSync();
    });
    tearDown(() => deleteTempDir(tmp));

    String write(String rel, String text, {Directory? under}) {
      final f = File(p.join((under ?? spec).path, rel));
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(text);
      return f.path;
    }

    /// The spec at api/spec/openapi.yaml with [schemaRef] as the body
    /// schema.
    String root(String schemaRef) => write('spec/openapi.yaml', '''
openapi: 3.0.3
info: {title: T, version: "1"}
paths:
  /pets:
    post:
      requestBody:
        content:
          application/json:
            schema: {\$ref: '${schemaRef.replaceAll("'", "''")}'}
      responses: {}
''');

    test('files in its folder tree, ".." included, are bundled', () async {
      write('spec/openapi.yaml', petSpec);
      write('spec/schemas/pet.yaml', petSchema);
      write('common/errors.yaml', errorSchema);
      // Moved into the tree: the root folder is api/, the spec's parent.
      final path = write(
        'openapi.yaml',
        petSpec
            .replaceAll('schemas/pet.yaml', 'spec/schemas/pet.yaml')
            .replaceAll('../common/', 'common/'),
      );
      final bundle = await loadOpenApiFromFile(path);
      expect(bundle.notes, isEmpty);
      expect(bundle.files, 2);
      expect(bundle.fileName, 'openapi.yaml');
      expect(bodyOf(bundle)['owner'], {'email': 'user@example.com'});
      final c = importOpenApiBundle(bundle).collections.single;
      expect(OpenApiSource.of(c)!.fileName, 'openapi.yaml');
      expect(OpenApiSource.of(c)!.url, isEmpty);
    });

    test('".." inside the tree is fine', () async {
      write('spec/schemas/pet.yaml', petSchema);
      write('spec/paths/x.yaml', '''
Wrapped: {\$ref: "../schemas/pet.yaml#/Pet"}
''');
      final bundle = await loadOpenApiFromFile(root('paths/x.yaml#/Wrapped'));
      expect(bundle.notes, isEmpty);
      expect(bodyOf(bundle)['name'], 'Rex');
    });

    test('nothing outside the folder is read', () async {
      final secret = write(
        'secret.yaml',
        'Pet: {type: object, properties: {leaked: {type: string}}}',
        under: tmp,
      );
      final cases = {
        '../../secret.yaml#/Pet': "outside the spec's folder",
        '%2e%2e/%2e%2e/secret.yaml#/Pet': "outside the spec's folder",
        '..%2F..%2Fsecret.yaml#/Pet': "outside the spec's folder",
        r'..\..\secret.yaml#/Pet': 'not a valid path',
        // Escapes that cannot be decoded: not hex, and not UTF-8.
        '%zz.yaml#/Pet': 'not a valid path',
        '%ff.yaml#/Pet': 'not a valid path',
        '${Uri.file(secret)}#/Pet': 'not a relative path',
        '$secret#/Pet': Platform.isWindows
            ? 'not a relative path'
            : 'absolute paths are not read',
        'http://127.0.0.1:9/x.yaml': 'URLs are not read for a local file',
        'missing.yaml#/Pet': 'not found',
        'schemas#/Pet': 'not a file',
      };
      Directory(
        p.join(spec.path, 'spec', 'schemas'),
      ).createSync(recursive: true);
      for (final e in cases.entries) {
        final bundle = await loadOpenApiFromFile(root(e.key));
        expect(bundle.files, 0, reason: e.key);
        expect(bundle.notes.single, contains('(${e.value})'), reason: e.key);
        expect(jsonEncode(bundle.document), isNot(contains('leaked')));
      }
    });

    test(
      'a symbolic link may not lead out of the folder',
      () async {
        final outside = Directory(p.join(tmp.path, 'outside'))..createSync();
        write('pet.yaml', petSchema, under: outside);
        write('spec/real/pet.yaml', petSchema);
        Link(
          p.join(spec.path, 'spec', 'out.yaml'),
        ).createSync(p.join(outside.path, 'pet.yaml'));
        Link(p.join(spec.path, 'spec', 'outdir')).createSync(outside.path);
        Link(
          p.join(spec.path, 'spec', 'in.yaml'),
        ).createSync(p.join(spec.path, 'spec', 'real', 'pet.yaml'));
        for (final ref in ['out.yaml#/Pet', 'outdir/pet.yaml#/Pet']) {
          final bundle = await loadOpenApiFromFile(root(ref));
          expect(bundle.files, 0, reason: ref);
          expect(
            bundle.notes.single,
            contains("(links to outside the spec's folder)"),
            reason: ref,
          );
        }
        final inside = await loadOpenApiFromFile(root('in.yaml#/Pet'));
        expect(inside.notes, isEmpty);
        expect(bodyOf(inside)['name'], 'Rex');
      },
      skip: Platform.isWindows ? 'symbolic links need privileges' : false,
    );

    test(
      'a picked file in a linked folder uses the real folder',
      () async {
        write('spec/schemas/pet.yaml', petSchema);
        final path = root('schemas/pet.yaml#/Pet');
        final link = Link(p.join(tmp.path, 'linked'))
          ..createSync(p.join(spec.path, 'spec'));
        final bundle = await loadOpenApiFromFile(
          p.join(link.path, p.basename(path)),
        );
        expect(bundle.notes, isEmpty);
        expect(bodyOf(bundle)['name'], 'Rex');
      },
      skip: Platform.isWindows ? 'symbolic links need privileges' : false,
    );

    test('an oversized file is refused, the rest imports', () async {
      write(
        'spec/big.yaml',
        'Pet: {type: object, description: "${'x' * 4000}"}',
      );
      final bundle = await loadOpenApiFromFile(
        root('big.yaml#/Pet'),
        limits: const SpecLimits(maxBytes: 2000),
      );
      expect(
        bundle.notes.single,
        contains('big.yaml#/Pet (big.yaml is larger'),
      );
      expect(importOpenApiBundle(bundle).requests, 1);
    });

    test('the document itself over the limit is an error', () async {
      final path = write('spec/huge.yaml', 'x' * 3000);
      await expectLater(
        loadOpenApiFromFile(path, limits: const SpecLimits(maxBytes: 2000)),
        throwsA(isA<SpecFetchException>()),
      );
    });

    test('a cycle between files ends', () async {
      write(
        'spec/a.yaml',
        'A: {type: object, properties: {b: {\$ref: "b.yaml#/B"}}}',
      );
      write(
        'spec/b.yaml',
        'B: {type: object, properties: {a: {\$ref: "a.yaml#/A"}, '
            'me: {\$ref: "#/B"}, root: {\$ref: "openapi.yaml#/info"}}}',
      );
      final bundle = await loadOpenApiFromFile(root('a.yaml#/A'));
      expect(bundle.files, 2);
      expect(bundle.notes, isEmpty);
      expect(bodyOf(bundle), isA<Map>());
    });

    test('a file that is not JSON or YAML is listed', () async {
      write('spec/bad.yaml', 'a: [unclosed');
      final bundle = await loadOpenApiFromFile(root('bad.yaml#/X'));
      expect(bundle.notes.single, contains('(not JSON or YAML)'));
    });

    test('without its folder (a sandboxed picker), refs are listed', () async {
      final text = File(root('schemas/pet.yaml#/Pet')).readAsStringSync();
      final bundle = await loadOpenApiFromFile(
        p.join(tmp.path, 'gone', 'openapi.yaml'),
        text: text,
      );
      expect(
        bundle.notes.single,
        contains('(the folder of the file could not be read)'),
      );
      expect(importOpenApiBundle(bundle).requests, 1);
    });

    test('text without a file reads no other files', () async {
      final text = File(root('schemas/pet.yaml#/Pet')).readAsStringSync();
      write('spec/schemas/pet.yaml', petSchema);
      final bundle = await openApiBundleFromText(text, fileName: 'api.yaml');
      expect(bundle.files, 0);
      expect(bundle.fileName, 'api.yaml');
      expect(
        bundle.notes.single,
        contains('(the folder of the file could not be read)'),
      );
    });

    test('a missing document is an error', () async {
      await expectLater(
        loadOpenApiFromFile(p.join(tmp.path, 'nope.yaml')),
        throwsA(isA<SpecFetchException>()),
      );
    });

    test('hasExternalRefs', () {
      expect(hasExternalRefs({r'$ref': '#/a'}), isFalse);
      expect(
        hasExternalRefs({
          'a': [
            {r'$ref': 'x.yaml'},
          ],
        }),
        isTrue,
      );
      expect(
        hasExternalRefs({
          'example': {r'$ref': 'x.yaml'},
        }),
        isFalse,
      );
      expect(
        hasExternalRefs({
          'properties': {
            'example': {r'$ref': 'x.yaml'},
          },
        }),
        isTrue,
        reason: 'a property may be called "example"',
      );
    });

    test('discriminator mappings to other files are bundled', () async {
      write(
        'spec/dog.yaml',
        'Dog: {type: object, properties: {bark: {type: boolean}}}',
      );
      write('spec/openapi.yaml', '''
openapi: 3.0.3
info: {title: T, version: "1"}
paths:
  /pets:
    post:
      requestBody:
        content:
          application/json:
            schema:
              oneOf: [{\$ref: "dog.yaml#/Dog"}]
              discriminator:
                propertyName: kind
                mapping: {dog: "dog.yaml#/Dog", cat: Cat}
      responses: {}
''');
      final bundle = await loadOpenApiFromFile(
        p.join(spec.path, 'spec', 'openapi.yaml'),
      );
      final schema =
          (bundle.document
              as Map)['paths']['/pets']['post']['requestBody']['content']['application/json']['schema'];
      expect(schema['discriminator']['mapping'], {
        'dog': '#/$bundleKey/f1/Dog',
        'cat': 'Cat',
      });
    });
  });

  test('a bundle adds to an existing report', () async {
    final tmp = Directory.systemTemp.createTempSync('aw-openapi-');
    addTearDown(() => deleteTempDir(tmp));
    final f = File(p.join(tmp.path, 'a.yaml'))
      ..writeAsStringSync(
        'openapi: 3.0.3\ninfo: {title: A, version: "1"}\n'
        'paths: {/a: {get: {responses: {}}}}\n',
      );
    final report = importOpenApiBundle(await loadOpenApiFromFile(f.path));
    importOpenApiBundle(await loadOpenApiFromFile(f.path), into: report);
    expect(report.collections, hasLength(2));
    expect(report.requests, 2);
    for (final CollectionModel c in report.collections) {
      expect(OpenApiSource.of(c)!.fileName, 'a.yaml');
    }
  });
}
