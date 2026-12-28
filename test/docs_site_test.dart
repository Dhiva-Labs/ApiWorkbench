import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/collection_docs.dart';
import 'package:api_workbench/services/docs_site.dart';
import 'package:flutter_test/flutter_test.dart';

final _at = DateTime(2026, 12, 1, 9, 30);

// Strings that would run or break a page if they were not escaped.
const _xss1 = '<script>alert(1)</script>';
const _xss2 = '"><img src=x onerror=alert(2)>';
const _xss3 = '</script><script>alert(3)</script>';

// Secrets that must never appear in any output.
const _bearer = 'bearer-secret-aaaa1111';
const _basicPass = 'basic-pass-bbbb2222';
const _apiKey = 'apikey-secret-cccc3333';
const _secretVar = 'secret-var-dddd4444';
const _awsKey = 'AKIAIOSFODNN7EXAMPLE';
const _awsSecret = 'wJalrXUtnFEMI-K7MDENG-bPxRfiCYEXAMPLEKEY';
const _oauthToken = 'oauth-access-eeee5555';
const _cookie = 'session=cookie-secret-ffff6666';
const _mqttPass = 'mqtt-pass-gggg7777';
const _sioToken = 'sio-token-hhhh8888';
const _queryKey = 'query-key-iiii9999';
const _pcSecret = 'sp ace+plus&amp-jjjj0000';

const _folder = 'A <img src=y onerror=alert(9)>';

const _secrets = {_secretVar, _pcSecret};

/// Everything the guards have to cover, in one collection.
CollectionModel evil() => CollectionModel(
  id: 'c1',
  name: 'Evil $_xss1 API',
  description: 'About $_xss2 and $_xss3',
  auth: AuthConfig(type: AuthType.bearer, bearerToken: _bearer),
  variables: [
    KV(key: 'baseUrl', value: 'https://api.example.com'),
    KV(key: 'token', value: _secretVar, secret: true),
  ],
  folders: {_folder: FolderMeta(description: 'folder $_xss2')},
  requests: [
    RequestModel(
      id: 'basic',
      name: 'Get <b>users</b> $_xss1',
      method: 'GET',
      url: '{{baseUrl}}/users?api_key=$_queryKey&page=2&q=$_pcSecret',
      folder: _folder,
      description: 'Lists. $_xss2 $_xss3',
      auth: AuthConfig(
        type: AuthType.basic,
        basicUser: 'ada',
        basicPassword: _basicPass,
      ),
      headers: [
        KV(key: 'X-Note', value: '$_xss2 "quoted"', description: _xss1),
        KV(key: 'Cookie', value: _cookie),
        KV(key: 'X-Api-Key', value: _apiKey),
        KV(key: 'Authorization', value: 'Bearer $_bearer'),
        KV(key: 'X-Token', value: '{{token}}'),
      ],
      assertions: [
        AssertionModel(
          kind: AssertKind.bodyContains,
          expected: '$_xss1 $_secretVar',
        ),
        AssertionModel(kind: AssertKind.statusEquals, expected: '200'),
      ],
      examples: [
        ResponseExample(
          name: 'ok $_xss3',
          body: '{"a":"$_xss2","k":"$_secretVar"}',
          headers: [KV(key: 'Set-Cookie', value: _cookie)],
        ),
      ],
    ),
    RequestModel(
      id: 'post',
      name: 'Create',
      method: 'POST',
      url: '{{baseUrl}}/users/:id',
      folder: '$_folder/B/C/D/E/F/G/H',
      auth: AuthConfig(type: AuthType.apiKey, apiKeyName: 'X-Key')
        ..apiKeyValue = _apiKey,
      bodyType: BodyType.json,
      body: '{"name":"$_xss2","pw":"$_secretVar","t":"{{token}}"}',
      pathVariables: [KV(key: 'id', value: '7')],
      preRequestScript: 'console.log("$_xss3")',
    ),
    RequestModel(
      id: 'aws',
      name: 'Signed',
      method: 'PUT',
      url: '{{baseUrl}}/s3',
      auth: AuthConfig(
        type: AuthType.awsV4,
        params: {
          'accessKey': _awsKey,
          'secretKey': _awsSecret,
          'region': 'us-east-1',
        },
      ),
    ),
    RequestModel(
      id: 'oauth',
      name: 'OAuth',
      url: '{{baseUrl}}/me',
      auth: AuthConfig(
        type: AuthType.oauth2,
        params: {'accessToken': _oauthToken},
      ),
    ),
    RequestModel(
      id: 'inherit',
      name: 'Inherits',
      url: '{{baseUrl}}/inherit',
      auth: AuthConfig(type: AuthType.inherit),
    ),
    RequestModel(
      id: 'ws',
      name: 'Live feed',
      kind: RequestKind.websocket,
      url: 'wss://example.com/feed',
      protocolConfig: {
        'subprotocols': 'chat, v2',
        'messages': [
          {'name': 'hello $_xss1', 'kind': 'json', 'body': '{"hi":1}'},
        ],
      },
    ),
    RequestModel(
      id: 'sse',
      name: 'Events',
      kind: RequestKind.sse,
      url: 'https://example.com/events',
      protocolConfig: {'defaultRetryMs': 1500},
    ),
    RequestModel(
      id: 'mqtt',
      name: 'Sensors',
      kind: RequestKind.mqtt,
      url: 'mqtt://broker.example.com:1883',
      protocolConfig: {
        'username': 'dev',
        'password': _mqttPass,
        'subscriptions': [
          {'topic': 'home/+/temp', 'qos': 1, 'enabled': true},
        ],
        'pubTopic': 'home/led',
        'pubPayload': 'on',
      },
    ),
    RequestModel(
      id: 'sio',
      name: 'Chat',
      kind: RequestKind.socketio,
      url: 'https://chat.example.com',
      protocolConfig: {
        'auth': '{"token":"$_sioToken"}',
        'listeners': [
          {'event': 'message', 'enabled': true},
        ],
        'emitEvent': 'say',
      },
    ),
    RequestModel(
      id: 'grpc',
      name: 'Greeter',
      kind: RequestKind.grpc,
      url: 'localhost:50051',
      protocolConfig: {
        'service': 'helloworld.Greeter',
        'method': 'SayHello',
        'source': 'proto',
        'protoPaths': ['/home/secret-user/protos/hello.proto'],
        'metadata': [
          {'key': 'authorization', 'value': 'Bearer $_bearer'},
          {'key': 'x-trace', 'value': 'abc'},
        ],
        'message': '{"name":"x"}',
      },
    ),
    // Names that collide once reduced to file-name characters.
    RequestModel(id: 'u1', name: 'Café', url: 'https://x.test/1'),
    RequestModel(id: 'u2', name: 'Cafe', url: 'https://x.test/2'),
    RequestModel(id: 'u3', name: 'CAFE', url: 'https://x.test/3'),
    RequestModel(id: 'u4', name: '日本語', url: 'https://x.test/4'),
    RequestModel(id: 'u5', name: '中文', url: 'https://x.test/5'),
    RequestModel(id: 'u6', name: '../../etc/passwd', url: 'https://x.test/6'),
    RequestModel(id: 'u7', name: 'CON', url: 'https://x.test/7'),
  ],
);

final _environments = [
  EnvironmentModel(
    name: 'Staging $_xss1',
    variables: [
      KV(key: 'host', value: 'staging-host-value-zzzz'),
      KV(key: 'apiToken', value: 'env-token-value-yyyy', secret: true),
    ],
  ),
];

Future<Map<String, String>> _site({
  List<String>? languages,
  CollectionModel? c,
}) => buildDocsSite(
  c ?? evil(),
  secrets: _secrets,
  environments: _environments,
  languages: languages,
  generatedAt: _at,
);

/// Relative targets of every `href` and `src` in [html].
Iterable<String> _links(String html) =>
    RegExp(r'''(?:href|src)="([^"]*)"''').allMatches(html).map((m) => m[1]!);

/// The entries of `search-index.js`.
List<Map<String, dynamic>> _indexOf(String js) {
  const head = 'window.DOCS_INDEX = ';
  expect(js, startsWith(head));
  final json = js.substring(head.length, js.lastIndexOf(';'));
  return (jsonDecode(json) as List).cast<Map<String, dynamic>>();
}

void main() {
  late Map<String, String> site;
  setUpAll(() async => site = await _site());

  group('site structure', () {
    test('has the shared files and one page per folder and request', () {
      expect(
        site.keys,
        containsAll(['index.html', 'style.css', 'site.js', 'search-index.js']),
      );
      final c = evil();
      final folders = {
        for (final r in c.requests)
          for (final f in CollectionModel.folderChain(r.folder)) f,
      };
      expect(
        site.keys.where((k) => k.startsWith('req-')).length,
        c.requests.length,
      );
      expect(
        site.keys.where((k) => k.startsWith('folder-')).length,
        folders.length,
      );
    });

    test('every link resolves inside the output and none go outside', () {
      for (final e in site.entries) {
        if (!e.key.endsWith('.html')) continue;
        for (final link in _links(e.value)) {
          expect(link, isNot(contains('://')), reason: '${e.key}: $link');
          expect(link, isNot(startsWith('/')), reason: '${e.key}: $link');
          if (link.startsWith('#')) continue;
          final file = link.split('#').first;
          expect(site, contains(file), reason: '${e.key} links to $link');
        }
      }
    });

    test('anchors that pages link to exist', () {
      final ids = RegExp(r'id="([^"]+)"');
      for (final e in site.entries.where((e) => e.key.endsWith('.html'))) {
        for (final link in _links(e.value).where((l) => l.startsWith('#'))) {
          expect(
            ids.allMatches(e.value).map((m) => m[1]),
            contains(link.substring(1)),
            reason: '${e.key}: $link',
          );
        }
      }
    });

    test('file names are safe and unique even when names collide', () {
      final lower = site.keys.map((k) => k.toLowerCase()).toSet();
      expect(lower.length, site.length, reason: 'case-insensitive clash');
      for (final k in site.keys) {
        expect(k, matches(RegExp(r'^[a-z0-9._-]+$')), reason: k);
        expect(k, isNot(contains('..')));
      }
      // Café, Cafe and CAFE all reduce to "caf"/"cafe": three pages.
      expect(site.keys.where((k) => RegExp(r'^req-caf').hasMatch(k)).length, 3);
      // Names with no ASCII letters still get distinct pages.
      expect(site.keys.where((k) => k.startsWith('req-item')).length, 2);
      for (final r in evil().requests) {
        final idx = _indexOf(site['search-index.js']!);
        expect(idx.any((e) => e['t'] == r.name), isTrue, reason: r.name);
      }
    });

    test('the index page: overview, auth, environments without values', () {
      final html = site['index.html']!;
      expect(html, contains('<h1 id="top">'));
      expect(html, contains('Bearer'));
      expect(html, contains('Environments (variable names only)'));
      expect(html, contains('host, apiToken'));
      expect(html, isNot(contains('staging-host-value-zzzz')));
      expect(html, isNot(contains('env-token-value-yyyy')));
      expect(
        html,
        contains('href="req-get-b-users-b-script-alert-1-script.html"'),
      );
    });

    test('a request page documents every part', () {
      final html = site['req-get-b-users-b-script-alert-1-script.html']!;
      expect(html, contains('<span class="badge m-get">GET</span>'));
      expect(html, contains('{{baseUrl}}/users'));
      expect(html, contains('Headers'));
      expect(html, contains('Tests'));
      expect(html, contains('Body contains'));
      expect(html, contains('Status equals'));
      expect(html, contains('Example:'));
      expect(html, contains('class="crumbs"'));
      expect(html, contains('aria-current="page"'));
      final post = site.entries.firstWhere(
        (e) => e.key.startsWith('req-create'),
      );
      expect(post.value, contains('<details class="script">'));
      expect(post.value, contains('Path variables'));
    });

    test('the sidebar mirrors the folder tree and opens the current path', () {
      final deep = site.entries.firstWhere(
        (e) => e.key.startsWith('req-create'),
      );
      final html = deep.value;
      for (final name in ['B', 'C', 'D', 'E', 'F', 'G', 'H']) {
        expect(html, contains('$name</a>'), reason: name);
      }
      // Root requests are listed; the long way down is breadcrumbed.
      expect(html, contains('class="tree"'));
      expect(
        RegExp(r'<ul class="tree">').allMatches(html).length,
        greaterThanOrEqualTo(8),
      );
      expect(html, contains('&rsaquo;'));
    });

    test('an empty collection is a valid one-page site', () async {
      final files = await buildDocsSite(
        CollectionModel(name: 'Empty'),
        generatedAt: _at,
      );
      expect(files.keys.toSet(), {
        'index.html',
        'style.css',
        'site.js',
        'search-index.js',
      });
      expect(files['index.html'], contains('no requests yet'));
      expect(_indexOf(files['search-index.js']!), isEmpty);
    });

    test('a very long folder list is capped in the sidebar', () async {
      final c = CollectionModel(
        name: 'Big',
        requests: [
          for (var i = 0; i < 200; i++)
            RequestModel(id: 'r$i', name: 'Req $i', url: 'https://x.test/$i'),
        ],
      );
      final files = await buildDocsSite(c, languages: [], generatedAt: _at);
      final page = files['req-req-199.html']!;
      expect(page, matches(RegExp(r'1[34]\d more')));
      expect(page, contains('aria-current="page"'));
      expect(page.length, lessThan(60 * 1024));
    });
  });

  group('safety', () {
    String all(Map<String, String> files) => files.values.join('\n');

    test('collection text is inert in every page', () {
      for (final e in site.entries.where((e) => e.key.endsWith('.html'))) {
        final html = e.value;
        expect(html, isNot(contains('<script>alert')), reason: e.key);
        expect(html, isNot(contains('</script><script>alert')), reason: e.key);
        expect(html, isNot(contains('<img')), reason: e.key);
        expect(html, isNot(contains('"><img')), reason: e.key);
        expect(html, isNot(contains('<b>users')), reason: e.key);
        // The only scripts are the two shared files.
        expect(
          RegExp(r'<script').allMatches(html).length,
          2,
          reason: '${e.key} has extra script tags',
        );
      }
      final req = site['req-get-b-users-b-script-alert-1-script.html']!;
      expect(req, contains('&lt;script&gt;alert(1)&lt;/script&gt;'));
      expect(req, contains('&quot;&gt;&lt;img src=x onerror=alert(2)&gt;'));
      expect(req, contains('&lt;/script&gt;&lt;script&gt;alert(3)'));
    });

    test('the search index is valid and cannot close a script element', () {
      final js = site['search-index.js']!;
      expect(js, isNot(contains('<')));
      expect(js, isNot(contains('>')));
      expect(js, isNot(contains('&')));
      expect(js, isNot(contains(' ')));
      final idx = _indexOf(js);
      expect(idx, isNotEmpty);
      for (final e in idx) {
        expect(e.keys.toSet(), {'t', 'u', 'd', 'b', 'f', 'h'});
        expect(e['h'], matches(RegExp(r'^[A-Za-z0-9_.#-]+$')));
        expect(site, contains(e['h']));
      }
      // The raw strings survive the round trip, for textContent to show.
      expect(idx.map((e) => e['t']), contains('Get <b>users</b> $_xss1'));
    });

    test('no secret appears in any file', () {
      final text = all(site);
      for (final s in [
        _bearer,
        _basicPass,
        _apiKey,
        _secretVar,
        _awsKey,
        _awsSecret,
        _oauthToken,
        _cookie,
        'cookie-secret-ffff6666',
        _mqttPass,
        _sioToken,
        _queryKey,
        _pcSecret,
        Uri.encodeQueryComponent(_pcSecret),
        Uri.encodeComponent(_pcSecret),
        base64Encode(utf8.encode('ada:$_basicPass')),
        base64Encode(utf8.encode('ada:$_basicPass')).replaceAll('=', ''),
        'secret-user',
      ]) {
        expect(text, isNot(contains(s)), reason: s);
      }
      expect(text, contains(docMask));
    });

    test('code samples keep placeholders and drop credentials', () {
      final req = site['req-get-b-users-b-script-alert-1-script.html']!;
      expect(req, contains('{{baseUrl}}/users'));
      expect(req, contains('{{token}}'));
      // The basic auth is shown as a mask, never as base64 of user:pass,
      // and the page says that it is a placeholder, not text to send.
      expect(req, contains('base64(ada:$docMask)'));
      expect(
        req,
        contains(
          'Basic auth: &quot;base64(user:password)&quot; in the samples is a '
          'placeholder, not text to send.',
        ),
      );
      final aws = site.entries.firstWhere(
        (e) => e.key.startsWith('req-signed'),
      );
      expect(aws.value, contains('AWS'));
      expect(aws.value, contains('not part of the samples'));
      expect(aws.value, isNot(contains('AWS4-HMAC')));
      expect(aws.value, isNot(contains('X-Amz')));
    });

    test('sample generation does not resolve variables', () async {
      final c = CollectionModel(
        name: 'V',
        variables: [KV(key: 'host', value: 'real.example.com')],
        requests: [
          RequestModel(name: 'r', url: '{{host}}/x?a={{v}}', method: 'POST'),
        ],
      );
      final files = await buildDocsSite(c, generatedAt: _at);
      final page = files.entries.firstWhere((e) => e.key.startsWith('req-r'));
      expect(page.value, contains('{{host}}/x?a={{v}}'));
      expect(page.value, isNot(contains('https://real.example.com')));
    });

    test('single page and Markdown are inert and masked too', () async {
      final html = await buildCollectionHtmlWithSamples(
        evil(),
        secrets: _secrets,
        generatedAt: _at,
      );
      final md = await buildCollectionMarkdownWithSamples(
        evil(),
        secrets: _secrets,
        generatedAt: _at,
      );
      expect(html, isNot(contains('<script>alert')));
      expect(html, isNot(contains('<img')));
      final prose = md.replaceAll(
        RegExp(r'^(`{3,}).*?^\1', multiLine: true, dotAll: true),
        '',
      );
      expect(prose, isNot(contains(RegExp(r'(?<!\\)<script>'))));
      expect(prose, isNot(contains(RegExp(r'(?<!\\)<img'))));
      for (final s in [_bearer, _basicPass, _apiKey, _secretVar, _cookie]) {
        expect(html, isNot(contains(s)), reason: s);
        expect(md, isNot(contains(s)), reason: s);
      }
      // Only the page's own two script elements open and close.
      expect(RegExp('<script').allMatches(html).length, 2);
      expect(RegExp('</script>').allMatches(html).length, 2);
      final tag = RegExp(
        r'<script type="application/json" id="docs-index">(.*?)</script>',
        dotAll: true,
      ).firstMatch(html)!;
      final idx = jsonDecode(tag[1]!) as List;
      expect(idx, isNotEmpty);
      expect(html, contains('id="q"'));
      expect(md, contains('<details><summary>cURL</summary>'));
    });
  });

  group('code samples', () {
    test('default set is six languages as tabs source', () {
      final req = site['req-create.html']!;
      for (final id in defaultDocLanguages) {
        expect(req, contains('data-lang="$id"'), reason: id);
      }
      expect(RegExp('class="sample"').allMatches(req).length, 6);
      expect(req, contains('<div class="label">Code samples</div>'));
    });

    test('every language can be chosen', () async {
      final files = await _site(languages: allDocLanguages);
      final req = files['req-create.html']!;
      expect(allDocLanguages.length, 19);
      expect(RegExp('class="sample"').allMatches(req).length, 19);
    });

    test('an empty list of languages gives no samples', () async {
      final files = await _site(languages: []);
      expect(files['req-create.html'], isNot(contains('class="samples"')));
    });

    test('an API key is in the sample as a header with a mask', () {
      final req = site['req-create.html']!;
      expect(req, contains('X-Key'));
      expect(req, contains(docMask));
    });

    test('the copy and tab script uses no innerHTML', () {
      final js = site['site.js']!;
      expect(js, isNot(contains('innerHTML')));
      expect(js, isNot(contains('outerHTML')));
      expect(js, isNot(contains('document.write')));
      expect(js, isNot(contains('eval(')));
      expect(js, contains('navigator.clipboard'));
      expect(js, contains('execCommand'));
      expect(js, contains("ev.key !== '/'"));
    });
  });

  group('other protocols', () {
    String page(String prefix) =>
        site.entries.firstWhere((e) => e.key.startsWith(prefix)).value;

    test('are not documented as HTTP', () {
      for (final (prefix, badge) in [
        ('req-live-feed', 'WS'),
        ('req-events', 'SSE'),
        ('req-sensors', 'MQTT'),
        ('req-chat', 'SIO'),
        ('req-greeter', 'gRPC'),
      ]) {
        final full = page(prefix);
        final html = full.substring(full.indexOf('<main'));
        expect(html, contains('>$badge</span>'), reason: prefix);
        expect(html, contains('Protocol:'), reason: prefix);
        expect(html, isNot(contains('class="samples"')), reason: prefix);
        expect(html, isNot(contains('badge m-get')), reason: prefix);
      }
    });

    test('show their settings and saved messages', () {
      expect(page('req-live-feed'), contains('chat, v2'));
      expect(page('req-live-feed'), contains('{&quot;hi&quot;:1}'));
      expect(page('req-events'), contains('1500 ms'));
      expect(page('req-sensors'), contains('home/+/temp'));
      expect(page('req-sensors'), contains('home/led'));
      expect(page('req-chat'), contains('message'));
      expect(page('req-chat'), contains('say'));
      final grpc = page('req-greeter');
      expect(grpc, contains('helloworld.Greeter'));
      expect(grpc, contains('SayHello'));
      expect(grpc, contains('x-trace'));
      expect(grpc, contains('proto definitions'));
    });
  });

  group('writing and zipping', () {
    test('writes a folder that opens from disk', () async {
      final dir = await Directory.systemTemp.createTemp('awdocs');
      addTearDown(() => dir.delete(recursive: true));
      final n = await writeDocsSite(site, Directory('${dir.path}/out'));
      expect(n, site.length);
      for (final k in site.keys) {
        expect(File('${dir.path}/out/$k').existsSync(), isTrue, reason: k);
      }
      expect(
        File('${dir.path}/out/index.html').readAsStringSync(),
        site['index.html'],
      );
    });

    test('refuses paths that leave the folder', () async {
      final dir = await Directory.systemTemp.createTemp('awdocs');
      addTearDown(() => dir.delete(recursive: true));
      for (final bad in ['../x.html', '/abs.html', 'a/../../b', r'a\b', '']) {
        expect(
          () => writeDocsSite({bad: 'x'}, dir),
          throwsArgumentError,
          reason: bad,
        );
      }
      expect(dir.listSync(), isEmpty);
      expect(() => zipDocsSite({'../x': 'y'}), throwsArgumentError);
    });

    test('zip entries inflate back to the same content', () {
      final bytes = zipDocsSite(site, root: 'docs', modified: _at);
      final read = _readZip(bytes);
      expect(read.keys.toSet(), {for (final k in site.keys) 'docs/$k'});
      for (final e in site.entries) {
        expect(read['docs/${e.key}'], e.value, reason: e.key);
      }
      // The same input gives the same bytes.
      expect(zipDocsSite(site, root: 'docs', modified: _at), bytes);
    });

    test('the system unzip accepts the archive', () async {
      final dir = await Directory.systemTemp.createTemp('awzip');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/d.zip')
        ..writeAsBytesSync(zipDocsSite(site, root: 'docs'));
      final r = await Process.run('python3', ['-m', 'zipfile', '-t', f.path]);
      if (r.exitCode == 127) return; // no python here
      expect(r.exitCode, 0, reason: '${r.stderr}');
    });

    test('docsStem makes safe stems', () {
      expect(docsStem('Shop API'), 'shop-api');
      expect(docsStem('???'), 'collection');
      expect(docsStem('日本'), 'collection');
      expect(docsStem('a' * 100).length, 60);
    });
  });

  test('the generators never reach Flutter', () {
    for (final entry in [
      'lib/services/docs_site.dart',
      'lib/services/collection_docs.dart',
    ]) {
      final seen = _reachable(entry);
      for (final banned in [
        'dart:ui',
        'package:flutter/',
        'package:flutter_test/',
        'package:native_dio_adapter/',
      ]) {
        final hit = seen.keys.where((k) => k.startsWith(banned)).firstOrNull;
        expect(hit, isNull, reason: '$entry reaches $hit via ${seen[hit]}');
      }
    }
  });
}

/// The files and libraries [entry] reaches through directives.
Map<String, String> _reachable(String entry) {
  final directive = RegExp(
    r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''',
    multiLine: true,
  );
  final lib = Directory('lib').absolute.path;
  final seen = <String, String>{entry: ''};
  final queue = [File(entry).absolute.path];
  final files = {queue.first};
  while (queue.isNotEmpty) {
    final path = queue.removeAt(0);
    for (final m in directive.allMatches(File(path).readAsStringSync())) {
      final uri = m[1]!;
      String? local;
      if (uri.startsWith('package:api_workbench/')) {
        local = '$lib/${uri.substring('package:api_workbench/'.length)}';
      } else if (!uri.contains(':')) {
        local = File(path).parent.uri.resolve(uri).toFilePath();
      } else {
        seen.putIfAbsent(uri, () => path);
      }
      if (local != null && files.add(local)) {
        seen[local] = path;
        queue.add(local);
      }
    }
  }
  return seen;
}

/// A small zip reader: name → text, via the central directory.
Map<String, String> _readZip(Uint8List z) {
  final d = ByteData.sublistView(z);
  var end = z.length - 22;
  while (d.getUint32(end, Endian.little) != 0x06054b50) {
    end--;
  }
  final count = d.getUint16(end + 10, Endian.little);
  var at = d.getUint32(end + 16, Endian.little);
  final out = <String, String>{};
  for (var i = 0; i < count; i++) {
    expect(d.getUint32(at, Endian.little), 0x02014b50);
    final method = d.getUint16(at + 10, Endian.little);
    final csize = d.getUint32(at + 20, Endian.little);
    final usize = d.getUint32(at + 24, Endian.little);
    final nlen = d.getUint16(at + 28, Endian.little);
    final xlen = d.getUint16(at + 30, Endian.little);
    final clen = d.getUint16(at + 32, Endian.little);
    final local = d.getUint32(at + 42, Endian.little);
    final name = utf8.decode(z.sublist(at + 46, at + 46 + nlen));
    final lnlen = d.getUint16(local + 26, Endian.little);
    final lxlen = d.getUint16(local + 28, Endian.little);
    final start = local + 30 + lnlen + lxlen;
    final raw = z.sublist(start, start + csize);
    final data = method == 8 ? ZLibDecoder(raw: true).convert(raw) : raw;
    expect(data.length, usize, reason: name);
    out[name] = utf8.decode(data);
    at += 46 + nlen + xlen + clen;
  }
  return out;
}
