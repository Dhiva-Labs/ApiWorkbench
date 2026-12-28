import 'dart:convert';

import '../models/models.dart';
import 'codegen/codegen.dart';
import 'auth/auth.dart' show resolveAuth;
import 'doc_export.dart' show maskSecrets;
import 'flows/flow_model.dart' show FlowConfig, flowStepLabel, runsAsFlow;

/// Shown in place of a secret. The same mask `doc_export.dart` uses.
const docMask = '\u2022\u2022\u2022\u2022\u2022\u2022';

/// Code sample languages shown when the caller does not choose: cURL,
/// Python, JavaScript, Go, Java and C#.
const defaultDocLanguages = [
  'curl',
  'python-requests',
  'js-fetch',
  'go-nethttp',
  'java-http',
  'csharp-httpclient',
];

/// Every code generator id, for "all languages".
List<String> get allDocLanguages => [for (final g in codeGenerators) g.id];

/// One generated code sample for a request.
class CodeSample {
  const CodeSample(this.id, this.label, this.code);

  /// The generator id, e.g. `python-requests`.
  final String id;

  /// Short name for a tab, e.g. `Python`.
  final String label;
  final String code;
}

/// A whole collection as one self-contained HTML page: inline styles, light
/// and dark colours, a table of contents, a search box and a badge per
/// method.
///
/// Everything from the collection is HTML-escaped. Secrets are masked: the
/// values in [secrets] (use `AppState.secretValues`) wherever they appear,
/// auth tokens and passwords, secret variables and the values of headers
/// that carry credentials. [generatedAt] is only for the footer. [samples]
/// (see [buildCodeSamples]) adds code samples to each HTTP request.
String buildCollectionHtml(
  CollectionModel c, {
  Set<String> secrets = const {},
  DateTime? generatedAt,
  Map<String, List<CodeSample>> samples = const {},
}) =>
    _renderHtml(DocBuilder(c, secrets, samples: samples).build(), generatedAt);

/// The same content as [buildCollectionHtml], as Markdown.
String buildCollectionMarkdown(
  CollectionModel c, {
  Set<String> secrets = const {},
  DateTime? generatedAt,
  Map<String, List<CodeSample>> samples = const {},
}) => _renderMarkdown(
  DocBuilder(c, secrets, samples: samples).build(),
  generatedAt,
);

/// [buildCollectionHtml] with code samples in [languages] (generator ids;
/// [defaultDocLanguages] when null).
Future<String> buildCollectionHtmlWithSamples(
  CollectionModel c, {
  Set<String> secrets = const {},
  List<String>? languages,
  DateTime? generatedAt,
}) async => buildCollectionHtml(
  c,
  secrets: secrets,
  generatedAt: generatedAt,
  samples: await buildCodeSamples(c, secrets: secrets, languages: languages),
);

/// [buildCollectionMarkdown] with code samples in [languages].
Future<String> buildCollectionMarkdownWithSamples(
  CollectionModel c, {
  Set<String> secrets = const {},
  List<String>? languages,
  DateTime? generatedAt,
}) async => buildCollectionMarkdown(
  c,
  secrets: secrets,
  generatedAt: generatedAt,
  samples: await buildCodeSamples(c, secrets: secrets, languages: languages),
);

// ---------------------------------------------------------------------------
// Document model: both renderers walk the same blocks.
// ---------------------------------------------------------------------------

sealed class DocBlock {
  const DocBlock();
}

class DocHeading extends DocBlock {
  const DocHeading(this.level, this.text, this.anchor, {this.badge});
  final int level;
  final String text;
  final String anchor;

  /// A method (or protocol) badge shown before the text.
  final String? badge;
}

/// Plain text, optionally led by a bold label.
class DocPara extends DocBlock {
  const DocPara(this.text, {this.label});
  final String text;
  final String? label;
}

class DocBullets extends DocBlock {
  const DocBullets(this.items, {this.label});
  final List<String> items;
  final String? label;
}

/// A request URL.
class DocUrl extends DocBlock {
  const DocUrl(this.text);
  final String text;
}

class DocTable extends DocBlock {
  const DocTable(this.label, this.columns, this.rows, {this.off = const {}});
  final String label;
  final List<String> columns;
  final List<List<String>> rows;

  /// Indexes of rows that are switched off.
  final Set<int> off;
}

class DocCode extends DocBlock {
  const DocCode(this.text, {this.lang = '', this.label});
  final String text;
  final String lang;
  final String? label;
}

/// Collapsed code, e.g. a script.
class DocDetails extends DocBlock {
  const DocDetails(this.summary, this.text);
  final String summary;
  final String text;
}

/// The title line of an example, with its status.
class DocExampleTitle extends DocBlock {
  const DocExampleTitle(this.name, this.status);
  final String name;
  final int status;
}

/// Code samples of one request, shown as tabs.
class DocSamples extends DocBlock {
  const DocSamples(this.samples, {this.note = ''});
  final List<CodeSample> samples;

  /// A line under the samples, e.g. that some auth is left out.
  final String note;
}

/// One searchable thing: a request or a folder.
class DocIndexEntry {
  DocIndexEntry({
    required this.title,
    required this.url,
    required this.description,
    required this.badge,
    required this.folder,
    required this.href,
  });

  final String title;
  final String url;
  final String description;
  final String badge;
  final String folder;

  /// Where the entry lives: `#sec-3` in a single page, a file in a site.
  String href;

  Map<String, String> toJson() => {
    't': title,
    'u': url,
    'd': description,
    'b': badge,
    'f': folder,
    'h': href,
  };
}

class DocPage {
  DocPage(this.title, this.blocks, this.requestCount, this.index);
  final String title;
  final List<DocBlock> blocks;
  final int requestCount;
  final List<DocIndexEntry> index;
}

// ---------------------------------------------------------------------------
// Collection → blocks
// ---------------------------------------------------------------------------

/// A folder in the collection tree. Its [children] are [DocNode]s and
/// [RequestModel]s in the order they first appear.
class DocNode {
  DocNode(this.name, this.path);
  final String name;
  final String path;
  final List<Object> children = [];
}

class DocBuilder {
  DocBuilder(this.c, this.secrets, {this.samples = const {}});

  final CollectionModel c;
  final Set<String> secrets;

  /// Code samples by request id (see [buildCodeSamples]).
  final Map<String, List<CodeSample>> samples;
  List<DocBlock> blocks = [];
  final List<DocIndexEntry> _index = [];
  var _anchors = 0;

  String m(String s) => maskSecrets(s, secrets);
  String _anchor() => 'sec-${++_anchors}';

  /// The collection's own blocks: title, description, auth, scripts and
  /// variables.
  List<DocBlock> intro() {
    final saved = blocks;
    blocks = [];
    blocks.add(DocHeading(1, m(c.name), 'top'));
    if (c.description.trim().isNotEmpty) {
      blocks.add(DocPara(m(c.description.trim())));
    }
    final auth = _authBlock('Auth', c.auth);
    if (auth != null) blocks.add(auth);
    _scripts(c.preRequestScript, c.testScript);
    // Names only: the code stays in the collection.
    if (c.libraries.isNotEmpty) {
      blocks.add(
        DocBullets([
          for (final n in c.libraries.keys) m(n),
        ], label: 'Script libraries'),
      );
    }
    _variables();
    final out = blocks;
    blocks = saved;
    return out;
  }

  /// A folder's description, auth and scripts.
  List<DocBlock> folderBlocks(String path) {
    final saved = blocks;
    blocks = [];
    final meta = c.folders[path];
    if (meta != null) {
      if (meta.description.trim().isNotEmpty) {
        blocks.add(DocPara(m(meta.description.trim())));
      }
      final auth = _authBlock('Folder auth', meta.auth);
      if (auth != null) blocks.add(auth);
      _scripts(meta.preRequestScript, meta.testScript);
    }
    final out = blocks;
    blocks = saved;
    return out;
  }

  /// Everything about [r] as blocks, led by a heading of [level].
  List<DocBlock> requestBlocks(RequestModel r, {int level = 1}) {
    final saved = blocks;
    blocks = [];
    _request(r, level, anchor: 'top');
    final out = blocks;
    blocks = saved;
    return out;
  }

  /// The folder tree: folders where their first request appears.
  DocNode tree() {
    final root = DocNode(c.name, '');
    final index = <String, DocNode>{'': root};
    for (final r in c.requests) {
      var parent = root;
      var path = '';
      if (r.folder.isNotEmpty) {
        for (final seg in r.folder.split('/')) {
          path = path.isEmpty ? seg : '$path/$seg';
          final p = parent;
          parent = index.putIfAbsent(path, () {
            final n = DocNode(seg, path);
            p.children.add(n);
            return n;
          });
        }
      }
      parent.children.add(r);
    }
    return root;
  }

  DocPage build() {
    blocks = intro();
    for (final child in tree().children) {
      _emit(child, 0);
    }
    return DocPage(m(c.name), blocks, c.requests.length, _index);
  }

  void _emit(Object node, int depth) {
    if (node is DocNode) {
      final anchor = _anchor();
      blocks.add(DocHeading(_level(2 + depth), m(node.name), anchor));
      _index.add(
        DocIndexEntry(
          title: m(node.name),
          url: '',
          description: _short(c.folders[node.path]?.description ?? ''),
          badge: '',
          folder: m(node.path),
          href: '#$anchor',
        ),
      );
      blocks.addAll(folderBlocks(node.path));
      for (final child in node.children) {
        _emit(child, depth + 1);
      }
    } else if (node is RequestModel) {
      _request(node, 2 + depth);
    }
  }

  String _short(String s) {
    final flat = m(s).replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= 240 ? flat : '${flat.substring(0, 240)}...';
  }

  /// The search entry for [r], pointing at [href].
  DocIndexEntry entryFor(RequestModel r, String href) => DocIndexEntry(
    title: m(r.name),
    url: _displayUrl(r.url),
    description: _short(r.description),
    badge: _badgeOf(r),
    folder: m(r.folder),
    href: href,
  );

  String _badgeOf(RequestModel r) =>
      r.kind == RequestKind.http ? r.method.toUpperCase() : r.kind.badge;

  /// A URL as docs show it: secret values and credential query values
  /// masked, `{{variables}}` kept.
  String _displayUrl(String url) => maskUrlQuery(m(url));

  int _level(int l) => l > 6 ? 6 : l;

  void _variables() {
    final vars = [
      for (final v in c.variables)
        if (v.enabled && v.key.isNotEmpty) v,
    ];
    if (vars.isEmpty) return;
    blocks.add(
      DocTable(
        'Variables',
        const ['Name', 'Value', 'Description'],
        [
          for (final v in vars)
            [
              m(v.key),
              v.secret ? (v.value.isEmpty ? '' : docMask) : m(v.value),
              m(v.description),
            ],
        ],
      ),
    );
  }

  void _scripts(String pre, String test) {
    if (pre.trim().isNotEmpty) {
      blocks.add(DocDetails('Pre-request script', m(pre)));
    }
    if (test.trim().isNotEmpty) {
      blocks.add(DocDetails('Test script', m(test)));
    }
  }

  void _request(RequestModel r, int level, {String? anchor}) {
    final badge = _badgeOf(r);
    final a = anchor ?? _anchor();
    blocks.add(DocHeading(_level(level), m(r.name), a, badge: badge));
    if (anchor == null) _index.add(entryFor(r, '#$a'));
    if (r.kind != RequestKind.http) {
      blocks.add(DocPara(r.kind.label, label: 'Protocol'));
    }
    if (r.url.isNotEmpty) blocks.add(DocUrl(_displayUrl(r.url)));
    if (r.description.trim().isNotEmpty) {
      blocks.add(DocPara(m(r.description.trim())));
    }

    List<String> row(KV k) => [m(k.key), _paramValue(k), m(k.description)];
    _kvTable('Path variables', [
      for (final k in r.pathVariables)
        if (k.key.isNotEmpty) k,
    ], row);
    _kvTable('Query parameters', [
      for (final k in r.params)
        if (k.key.isNotEmpty) k,
    ], row);
    final headers = [
      for (final k in r.headers)
        if (k.key.isNotEmpty) k,
    ];
    _kvTable(
      'Headers',
      headers,
      (k) => [
        m(k.key),
        isSensitiveHeader(k.key) ? maskHeaderValue(m(k.value)) : m(k.value),
        m(k.description),
      ],
    );
    if (r.kind == RequestKind.http) {
      _body(r);
    } else {
      _protocol(r);
    }

    final (auth, source) = _resolveAuth(r);
    final authBlock = _authBlock('Auth', auth, from: source);
    if (authBlock != null) blocks.add(authBlock);
    final shown = samples[r.id];
    if (shown != null && shown.isNotEmpty) {
      blocks.add(DocSamples(shown, note: _sampleNote(auth)));
    }
    _assertions(r);
    _scripts(r.preRequestScript, r.testScript);

    for (final e in r.examples) {
      _example(e);
    }
  }

  String _paramValue(KV k) => maskParamValue(k.key, m(k.value));

  String _sampleNote(AuthConfig a) => switch (a.type) {
    AuthType.none ||
    AuthType.inherit ||
    AuthType.bearer ||
    AuthType.apiKey => '',
    // The samples cannot hold the real header (it would give the password
    // away), and what they show instead must not be sent as written.
    AuthType.basic =>
      a.basicUser.isEmpty && a.basicPassword.isEmpty
          ? ''
          : 'Basic auth: "base64(user:password)" in the samples is a '
                'placeholder, not text to send. Put the Base64 of the user '
                'name, a colon and the password in its place (with cURL, '
                'use -u user:password instead of the header).',
    _ => '${a.type.label} auth is not part of the samples.',
  };

  void _assertions(RequestModel r) {
    if (r.assertions.isEmpty) return;
    blocks.add(
      DocTable(
        'Tests',
        const ['Check', 'Target', 'Expected'],
        [
          for (final a in r.assertions)
            [
              a.kind.label,
              a.kind.hasTarget ? m(a.target) : '',
              !a.kind.hasExpected
                  ? ''
                  : a.kind == AssertKind.jsonSchema
                  ? m(_oneLine(a.expected))
                  : m(a.expected),
            ],
        ],
        off: {
          for (var i = 0; i < r.assertions.length; i++)
            if (!r.assertions[i].enabled) i,
        },
      ),
    );
  }

  /// A schema on one line, cut short: the table shows what is checked.
  static String _oneLine(String s) {
    final t = s.trim().replaceAll(RegExp(r'\s+'), ' ');
    return t.length <= 120 ? t : '${t.substring(0, 117)}...';
  }

  // -- WebSocket, Socket.IO, MQTT, SSE and gRPC -----------------------------
  //
  // Read straight from the saved JSON so this file stays free of the
  // connection code. Credentials are masked; local file paths are left out.

  String _txt(Object? v) => v == null ? '' : m('$v');

  /// A value that may hold a credential: a mask unless it is empty or only
  /// `{{variables}}`.
  String _cred(Object? v) {
    final s = v == null ? '' : '$v';
    if (s.isEmpty) return '(empty)';
    return _onlyVariables(s) ? m(s) : docMask;
  }

  String _yes(Object? v, [bool dflt = false]) =>
      (v is bool ? v : dflt) ? 'yes' : 'no';

  List<Map<String, dynamic>> _maps(Object? v) => [
    if (v is List)
      for (final e in v)
        if (e is Map) e.cast<String, dynamic>(),
  ];

  void _protocol(RequestModel r) {
    final j = r.protocolConfig;
    final facts = <String>[];
    switch (r.kind) {
      case RequestKind.http:
        return;
      case RequestKind.websocket:
        final sub = _txt(j['subprotocols']).trim();
        if (sub.isNotEmpty) facts.add('Subprotocols: $sub');
        final ping = j['pingSeconds'];
        if (ping is num && ping > 0) facts.add('Ping every $ping s');
        facts.add('Reconnect automatically: ${_yes(j['autoReconnect'])}');
        _facts(facts);
        for (final msg in _maps(j['messages'])) {
          final body = _txt(msg['body']);
          if (body.isEmpty && _txt(msg['name']).isEmpty) continue;
          blocks.add(
            DocCode(
              _cap(body),
              lang: msg['kind'] == 'json' ? 'json' : '',
              label:
                  'Saved message: ${_txt(msg['name']).isEmpty ? '(unnamed)' : _txt(msg['name'])} (${_txt(msg['kind'])})',
            ),
          );
        }
      case RequestKind.sse:
        // As SseSettings reads it: the saved choice (`reconnect`, or an
        // older `autoReconnect: false`), else only a GET stream reconnects.
        final choice = j['reconnect'] is bool
            ? j['reconnect']
            : (j['autoReconnect'] == false ? false : null);
        final get = r.method.toUpperCase() != 'POST';
        facts.add('Reconnect automatically: ${_yes(choice, get)}');
        final retry = j['defaultRetryMs'];
        if (retry is num) facts.add('Retry delay: $retry ms');
        _facts(facts);
      case RequestKind.socketio:
        facts.add(
          'Path: ${_txt(j['path']).isEmpty ? '/socket.io' : _txt(j['path'])}',
        );
        if (_txt(j['transports']).isNotEmpty) {
          facts.add('Transports: ${_txt(j['transports'])}');
        }
        if (_txt(j['auth']).trim().isNotEmpty) {
          facts.add('Auth payload: ${_cred(j['auth'])}');
        }
        facts.add('Reconnect automatically: ${_yes(j['reconnection'])}');
        _facts(facts);
        final listeners = _maps(j['listeners']);
        if (listeners.isNotEmpty) {
          blocks.add(
            DocTable(
              'Listens for events',
              const ['Event'],
              [
                for (final l in listeners) [_txt(l['event'])],
              ],
              off: {
                for (var i = 0; i < listeners.length; i++)
                  if (listeners[i]['enabled'] == false) i,
              },
            ),
          );
        }
        if (_txt(j['emitEvent']).isNotEmpty) {
          blocks.add(DocPara(_txt(j['emitEvent']), label: 'Emits event'));
          for (final a in _maps(j['args'])) {
            final body = _txt(a['body']);
            if (body.isEmpty) continue;
            blocks.add(
              DocCode(
                _cap(body),
                lang: a['kind'] == 'json' ? 'json' : '',
                label: 'Event argument (${_txt(a['kind'])})',
              ),
            );
          }
        }
      case RequestKind.mqtt:
        if (_txt(j['clientId']).isNotEmpty) {
          facts.add('Client id: ${_txt(j['clientId'])}');
        }
        if (_txt(j['username']).isNotEmpty) {
          facts.add('Username: ${_txt(j['username'])}');
        }
        if (_txt(j['password']).isNotEmpty) {
          facts.add('Password: ${_cred(j['password'])}');
        }
        final keep = j['keepAlive'];
        if (keep is num) facts.add('Keep-alive: $keep s');
        facts.add('Clean session: ${_yes(j['cleanSession'], true)}');
        if (j['willEnabled'] == true) {
          facts.add(
            'Last will: topic ${_txt(j['willTopic'])}, QoS ${_txt(j['willQos'])}'
            '${j['willRetain'] == true ? ', retained' : ''}',
          );
        }
        _facts(facts);
        final subs = _maps(j['subscriptions']);
        if (subs.isNotEmpty) {
          blocks.add(
            DocTable(
              'Subscriptions',
              const ['Topic', 'QoS'],
              [
                for (final x in subs) [_txt(x['topic']), _txt(x['qos'])],
              ],
              off: {
                for (var i = 0; i < subs.length; i++)
                  if (subs[i]['enabled'] == false) i,
              },
            ),
          );
        }
        if (_txt(j['pubTopic']).isNotEmpty) {
          blocks.add(
            DocPara(
              '${_txt(j['pubTopic'])} (QoS ${_txt(j['pubQos'])}'
              '${j['pubRetain'] == true ? ', retained' : ''})',
              label: 'Publishes to',
            ),
          );
          if (_txt(j['pubPayload']).isNotEmpty) {
            blocks.add(
              DocCode(
                _cap(_txt(j['pubPayload'])),
                lang: j['pubKind'] == 'json' ? 'json' : '',
                label: 'Publish payload (${_txt(j['pubKind'])})',
              ),
            );
          }
        }
      case RequestKind.grpc:
        if (_txt(j['service']).isNotEmpty) {
          facts.add('Service: ${_txt(j['service'])}');
        }
        if (_txt(j['method']).isNotEmpty) {
          facts.add('Method: ${_txt(j['method'])}');
        }
        facts.add(
          'Schema from: ${j['source'] == 'proto' ? '.proto definitions' : 'server reflection'}',
        );
        facts.add('TLS: ${_yes(j['tls'])}');
        final dl = j['deadlineMs'];
        if (dl is num && dl > 0) facts.add('Deadline: $dl ms');
        _facts(facts);
        final meta = _maps(
          j['metadata'],
        ).where((x) => _txt(x['key']).isNotEmpty);
        if (meta.isNotEmpty) {
          final list = meta.toList();
          blocks.add(
            DocTable(
              'Metadata',
              const ['Name', 'Value'],
              [
                for (final x in list)
                  [
                    _txt(x['key']),
                    isSensitiveHeader(_txt(x['key']))
                        ? maskHeaderValue(_txt(x['value']))
                        : _txt(x['value']),
                  ],
              ],
              off: {
                for (var i = 0; i < list.length; i++)
                  if (list[i]['enabled'] == false) i,
              },
            ),
          );
        }
        final msg = _txt(j['message']).trim();
        if (msg.isNotEmpty && msg != '{}') {
          blocks.add(
            DocCode(_cap(msg), lang: 'json', label: 'Request message'),
          );
        }
        final proto = _txt(j['protoText']);
        if (proto.trim().isNotEmpty) {
          blocks.add(DocDetails('Proto definition', _cap(proto)));
        }
    }
    // The steps the runner and the CLI run (WebSocket, SSE, gRPC).
    final steps = runsAsFlow(r.kind) ? FlowConfig.of(r).steps : const [];
    if (steps.isNotEmpty) {
      blocks.add(
        DocBullets([
          for (var i = 0; i < steps.length; i++)
            '${i + 1}. ${m(flowStepLabel(steps[i]))}',
        ], label: 'Flow (${steps.length} step${steps.length == 1 ? '' : 's'})'),
      );
    }
  }

  void _facts(List<String> facts) {
    if (facts.isNotEmpty) blocks.add(DocBullets(facts, label: 'Connection'));
  }

  void _kvTable(String label, List<KV> rows, List<String> Function(KV) cells) {
    if (rows.isEmpty) return;
    final withDesc = rows.any((k) => k.description.isNotEmpty);
    blocks.add(
      DocTable(
        label,
        withDesc
            ? const ['Name', 'Value', 'Description']
            : const ['Name', 'Value'],
        [for (final k in rows) withDesc ? cells(k) : cells(k).take(2).toList()],
        off: {
          for (var i = 0; i < rows.length; i++)
            if (!rows[i].enabled) i,
        },
      ),
    );
  }

  void _body(RequestModel r) {
    switch (r.bodyType) {
      case BodyType.none:
        return;
      case BodyType.formUrlEncoded || BodyType.formData:
        final fields = [
          for (final f in r.formFields)
            if (f.key.isNotEmpty) f,
        ];
        if (fields.isEmpty) return;
        blocks.add(
          DocTable(
            'Body (${r.bodyType.label})',
            const ['Field', 'Value'],
            [
              for (final f in fields)
                // A field named password or client_secret is masked like a
                // query parameter of that name (and like the code samples).
                [m(f.key), f.isFile ? '(file) ${m(f.value)}' : _paramValue(f)],
            ],
            off: {
              for (var i = 0; i < fields.length; i++)
                if (!fields[i].enabled) i,
            },
          ),
        );
      case BodyType.binary:
        blocks.add(
          const DocPara(
            'a file is sent as the body',
            label: 'Body (Binary file)',
          ),
        );
      case BodyType.graphql:
        if (r.body.trim().isNotEmpty) {
          blocks.add(
            DocCode(m(r.body), lang: 'graphql', label: 'Body (GraphQL)'),
          );
        }
        if (r.graphqlVariables.trim().isNotEmpty) {
          blocks.add(
            DocCode(
              m(r.graphqlVariables),
              lang: 'json',
              label: 'GraphQL variables',
            ),
          );
        }
      case BodyType.json || BodyType.text || BodyType.xml:
        if (r.body.trim().isEmpty) return;
        blocks.add(
          DocCode(
            _cap(m(r.body)),
            lang: switch (r.bodyType) {
              BodyType.json => 'json',
              BodyType.xml => 'xml',
              _ => '',
            },
            label: 'Body (${r.bodyType.label})',
          ),
        );
    }
  }

  /// The auth a request uses and where it comes from.
  (AuthConfig, String) _resolveAuth(RequestModel r) {
    if (r.auth.type != AuthType.inherit) return (r.auth, '');
    for (final path in CollectionModel.folderChain(r.folder).reversed) {
      final f = c.folders[path];
      if (f != null && f.auth.type != AuthType.inherit) {
        return (f.auth, 'the folder ${m(path.split('/').last)}');
      }
    }
    if (c.auth.type == AuthType.inherit) return (AuthConfig(), '');
    return (c.auth, 'the collection');
  }

  /// A short description of [a], or null for no auth and for inherit (which
  /// [_resolveAuth] has already followed). Only the type and non-secret
  /// settings are named; secrets are masked.
  DocBlock? _authBlock(String label, AuthConfig a, {String from = ''}) {
    if (a.type == AuthType.none || a.type == AuthType.inherit) return null;
    final lines = <String>[];
    switch (a.type) {
      case AuthType.bearer:
        lines.add('Token: ${_secretValue(a.bearerToken)}');
      case AuthType.basic:
        lines.add('Username: ${m(a.basicUser)}');
        lines.add('Password: ${_secretValue(a.basicPassword)}');
      case AuthType.apiKey:
        lines.add('Key: ${m(a.apiKeyName)}');
        lines.add('Value: ${_secretValue(a.apiKeyValue)}');
        lines.add('Sent in: ${a.apiKeyInHeader ? 'header' : 'query string'}');
      default:
        break;
    }
    final text = from.isEmpty ? a.type.label : '${a.type.label} (from $from)';
    return lines.isEmpty
        ? DocPara(text, label: label)
        : DocBullets([text, ...lines], label: label);
  }

  /// A secret shown as a mask, unless it is only a `{{variable}}` name,
  /// which documents where the value comes from and is not itself secret.
  String _secretValue(String v) {
    if (v.isEmpty) return '(empty)';
    return _onlyVariables(v) ? m(v) : docMask;
  }

  void _example(ResponseExample e) {
    blocks.add(DocExampleTitle(m(e.name), e.statusCode));
    final o = e.originalRequest;
    if (o != null) {
      blocks.add(
        DocPara('${o.method.toUpperCase()} ${m(o.url)}', label: 'Request'),
      );
    }
    blocks.add(
      DocPara('${e.statusCode} ${m(e.statusText)}'.trim(), label: 'Status'),
    );
    final headers = [
      for (final h in e.headers)
        if (h.key.isNotEmpty) h,
    ];
    if (headers.isNotEmpty) {
      blocks.add(
        DocTable(
          'Response headers',
          const ['Name', 'Value'],
          [
            for (final h in headers)
              [
                m(h.key),
                isSensitiveHeader(h.key)
                    ? maskHeaderValue(m(h.value))
                    : m(h.value),
              ],
          ],
        ),
      );
    }
    if (e.body.isNotEmpty) {
      var body = m(e.body);
      var lang = '';
      try {
        body = const JsonEncoder.withIndent('  ').convert(jsonDecode(body));
        lang = 'json';
      } catch (_) {
        final type = (e.contentType ?? '').toLowerCase();
        if (type.contains('xml')) lang = 'xml';
        if (type.contains('html')) lang = 'html';
      }
      blocks.add(DocCode(_cap(body), lang: lang, label: 'Response body'));
    }
  }
}

/// True for query parameters that carry credentials: their values are
/// masked.
bool isSensitiveParam(String name) {
  final n = name.toLowerCase();
  return n == 'key' ||
      n == 'auth' ||
      n.contains('token') ||
      n.contains('secret') ||
      n.contains('password') ||
      n.contains('passwd') ||
      n.contains('apikey') ||
      n.contains('api-key') ||
      n.contains('api_key') ||
      n.contains('access_key') ||
      n.contains('signature');
}

/// The [value] of the query parameter or form field [name] as docs show it:
/// the mask when the name says it is a credential, with an empty value and
/// `{{variable}}` references left readable.
String maskParamValue(String name, String value) =>
    !isSensitiveParam(name) || value.isEmpty || _onlyVariables(value)
    ? value
    : docMask;

/// [url] with credential query values (`?api_key=...`) and a password in
/// the user-info part masked. `{{variables}}` stay readable.
String maskUrlQuery(String url) => _maskUrl(url, docMask);

String _maskUrl(String url, String mask) {
  var out = url.replaceAllMapped(RegExp(r'([?&])([^=&#]+)=([^&#]*)'), (m) {
    final v = m[3]!;
    if (v.isEmpty || _onlyVariables(v) || !isSensitiveParam(m[2]!)) {
      return m[0]!;
    }
    return '${m[1]}${m[2]}=$mask';
  });
  out = out.replaceAllMapped(RegExp(r'(://[^/@:\s?#]*:)([^/@\s?#]+)(@)'), (m) {
    return _onlyVariables(m[2]!) ? m[0]! : '${m[1]}$mask${m[3]}';
  });
  return out;
}

// ---------------------------------------------------------------------------
// Code samples
// ---------------------------------------------------------------------------

/// Stands in for a secret while a sample is generated, so that URL building
/// and percent-encoding leave it alone; it is swapped for [docMask] after.
const _sentinel = 'zzawmaskzz';

String _secretsTo(String text, Set<String> secrets, String mask) {
  var out = text;
  final sorted = secrets.where((s) => s.length >= 4).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final s in sorted) {
    out = out.replaceAll(s, mask);
  }
  return out;
}

/// Code samples for the HTTP requests of [c], by request id, in the
/// generators named by [languages] ([defaultDocLanguages] when null).
///
/// `{{variables}}` stay as placeholders. Credentials never reach a
/// generator: the request is copied with its secrets replaced first (auth
/// tokens and passwords, secret variable values, credential headers and
/// query values), and the output is masked again. Auth schemes that sign or
/// exchange tokens (OAuth, AWS and the like) are left out of the samples.
/// Requests that cannot be turned into code (an empty URL) get none.
Future<Map<String, List<CodeSample>>> buildCodeSamples(
  CollectionModel c, {
  Set<String> secrets = const {},
  List<String>? languages,
}) async {
  final gens = <CodeGenerator>[];
  for (final id in languages ?? defaultDocLanguages) {
    for (final g in codeGenerators) {
      if (g.id == id && !gens.contains(g)) gens.add(g);
    }
  }
  if (gens.isEmpty) return {};
  final perLanguage = <String, int>{};
  for (final g in gens) {
    perLanguage[g.language] = (perLanguage[g.language] ?? 0) + 1;
  }
  String tab(CodeGenerator g) => g.language == 'Shell'
      ? g.library
      : perLanguage[g.language] == 1
      ? g.language
      : g.label;

  final out = <String, List<CodeSample>>{};
  for (final r in c.requests) {
    if (r.kind != RequestKind.http || r.url.trim().isEmpty) continue;
    final SnippetRequest snippet;
    try {
      snippet = await resolveSnippetRequest(
        _sampleRequest(r, c, secrets),
        const {},
        unresolved: true,
      );
    } on RequestBuildException {
      continue;
    } on FormatException {
      continue;
    }
    final list = <CodeSample>[];
    for (final g in gens) {
      final String code;
      try {
        code = g.generate(snippet);
      } on FormatException {
        continue;
      }
      list.add(
        CodeSample(
          g.id,
          tab(g),
          maskSecrets(code.replaceAll(_sentinel, docMask), secrets),
        ),
      );
    }
    if (list.isNotEmpty) out[r.id] = list;
  }
  return out;
}

/// A copy of [r] that is safe to hand to a code generator.
RequestModel _sampleRequest(
  RequestModel r,
  CollectionModel c,
  Set<String> secrets,
) {
  String mk(String s) => _secretsTo(s, secrets, _sentinel);
  String vars(String v) => v.isEmpty || _onlyVariables(v) ? mk(v) : _sentinel;
  final auth = resolveAuth(r, c);
  final x = r.clone()
    ..examples = []
    ..assertions = []
    ..auth = AuthConfig()
    ..url = _maskUrl(mk(r.url), _sentinel)
    ..body = mk(r.body)
    ..graphqlVariables = mk(r.graphqlVariables);
  for (final k in [...x.params, ...x.pathVariables, ...x.formFields]) {
    k.key = mk(k.key);
    k.value = mk(k.value);
  }
  for (final k in x.params) {
    if (isSensitiveParam(k.key)) k.value = vars(k.value);
  }
  for (final k in x.formFields) {
    if (!k.isFile && isSensitiveParam(k.key)) k.value = vars(k.value);
  }
  for (final h in x.headers) {
    h.key = mk(h.key);
    h.value = isSensitiveHeader(h.key)
        ? maskHeaderValue(mk(h.value)).replaceAll(docMask, _sentinel)
        : mk(h.value);
  }
  switch (auth.type) {
    case AuthType.bearer when auth.bearerToken.isNotEmpty:
      x.headers.add(
        KV(key: 'Authorization', value: 'Bearer ${vars(auth.bearerToken)}'),
      );
    case AuthType.basic
        when auth.basicUser.isNotEmpty || auth.basicPassword.isNotEmpty:
      x.headers.add(
        KV(
          key: 'Authorization',
          value:
              'Basic base64(${mk(auth.basicUser)}:${vars(auth.basicPassword)})',
        ),
      );
    case AuthType.apiKey
        when auth.apiKeyName.isNotEmpty && auth.apiKeyValue.isNotEmpty:
      final kv = KV(key: mk(auth.apiKeyName), value: vars(auth.apiKeyValue));
      (auth.apiKeyInHeader ? x.headers : x.params).add(kv);
    default:
      break;
  }
  return x;
}

bool _onlyVariables(String v) =>
    v.replaceAll(RegExp(r'\{\{[^{}]*\}\}'), '').trim().isEmpty;

String _cap(String s, [int max = 100 * 1024]) => s.length <= max
    ? s
    : '${s.substring(0, max)}\n… (${s.length - max} more characters not shown)';

/// True for headers that carry credentials: their values are masked.
bool isSensitiveHeader(String name) {
  final n = name.toLowerCase();
  return n == 'authorization' ||
      n == 'proxy-authorization' ||
      n == 'cookie' ||
      n == 'set-cookie' ||
      n.contains('api-key') ||
      n.contains('apikey') ||
      n.contains('token') ||
      n.contains('secret') ||
      n.contains('password');
}

/// A credential header's value as docs show it: the mask, with the scheme
/// word (`Bearer`) kept and `{{variable}}` references left readable.
String maskHeaderValue(String v) {
  if (v.trim().isEmpty) return '';
  if (_onlyVariables(v)) return v;
  final scheme = RegExp(
    r'^(Bearer|Basic|Digest|Token|Hawk|OAuth)\s+(.*)$',
    caseSensitive: false,
  ).firstMatch(v.trim());
  if (scheme != null) {
    final rest = scheme.group(2)!;
    return '${scheme.group(1)} ${_onlyVariables(rest) ? rest : docMask}';
  }
  return docMask;
}

// ---------------------------------------------------------------------------
// HTML
// ---------------------------------------------------------------------------

String escapeHtml(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');

String docBadgeClass(String badge) => switch (badge) {
  'GET' => 'm-get',
  'POST' => 'm-post',
  'PUT' => 'm-put',
  'PATCH' => 'm-patch',
  'DELETE' => 'm-delete',
  'QUERY' => 'm-query',
  _ => 'm-other',
};

String docStatusClass(int code) {
  if (code >= 200 && code < 300) return 's-ok';
  if (code >= 300 && code < 400) return 's-redirect';
  if (code >= 400 && code < 500) return 's-client';
  if (code >= 500) return 's-server';
  return 's-other';
}

String _renderHtml(DocPage doc, DateTime? generatedAt) {
  final b = StringBuffer();
  b.writeln('<!doctype html>');
  b.writeln('<html lang="en">');
  b.writeln('<head>');
  b.writeln('<meta charset="utf-8">');
  b.writeln(
    '<meta name="viewport" content="width=device-width, initial-scale=1">',
  );
  b.writeln('<meta name="color-scheme" content="light dark">');
  b.writeln('<title>${escapeHtml(doc.title)} - API documentation</title>');
  b.writeln('<style>$docCss</style>');
  b.writeln('</head>');
  b.writeln('<body>');
  b.writeln('<div class="wrap">');

  // Table of contents.
  b.writeln(
    '<nav class="toc">$docSearchBox<details open><summary>Contents</summary><ul>',
  );
  for (final blk in doc.blocks) {
    if (blk is! DocHeading || blk.level == 1) continue;
    final depth = blk.level - 2;
    b.write('<li class="d$depth"><a href="#${blk.anchor}">');
    if (blk.badge != null) {
      b.write(
        '<span class="badge ${docBadgeClass(blk.badge!)}">${escapeHtml(blk.badge!)}</span> ',
      );
    }
    b.writeln('${escapeHtml(blk.text)}</a></li>');
  }
  b.writeln('</ul></details></nav>');

  b.writeln('<main>');
  for (final blk in doc.blocks) {
    renderDocBlockHtml(b, blk);
  }
  final stamp = (generatedAt ?? DateTime.now()).toString().substring(0, 16);
  b.writeln(
    '<footer>${doc.requestCount} request${doc.requestCount == 1 ? '' : 's'} '
    '&middot; generated by ApiWorkbench on ${escapeHtml(stamp)}</footer>',
  );
  b.writeln('</main>');
  b.writeln('</div>');
  b.writeln(
    '<script type="application/json" id="docs-index">'
    '${docIndexJson(doc.index)}</script>',
  );
  b.writeln('<script>$docJs</script>');
  b.writeln('</body>');
  b.writeln('</html>');
  return b.toString();
}

void renderDocBlockHtml(StringBuffer b, DocBlock blk) {
  switch (blk) {
    case DocHeading():
      b.write('<h${blk.level} id="${blk.anchor}">');
      if (blk.badge != null) {
        b.write(
          '<span class="badge ${docBadgeClass(blk.badge!)}">${escapeHtml(blk.badge!)}</span> ',
        );
      }
      b.writeln('${escapeHtml(blk.text)}</h${blk.level}>');
    case DocPara():
      final label = blk.label == null
          ? ''
          : '<strong>${escapeHtml(blk.label!)}:</strong> ';
      b.writeln('<p class="para">$label${escapeHtml(blk.text)}</p>');
    case DocBullets():
      if (blk.label != null) {
        b.writeln('<div class="label">${escapeHtml(blk.label!)}</div>');
      }
      b.writeln('<ul class="facts">');
      for (final i in blk.items) {
        b.writeln('<li>${escapeHtml(i)}</li>');
      }
      b.writeln('</ul>');
    case DocUrl():
      b.writeln('<p><code class="url">${escapeHtml(blk.text)}</code></p>');
    case DocTable():
      b.writeln('<div class="label">${escapeHtml(blk.label)}</div>');
      b.writeln('<div class="tw"><table><thead><tr>');
      for (final c in blk.columns) {
        b.write('<th>${escapeHtml(c)}</th>');
      }
      b.writeln('</tr></thead><tbody>');
      for (var i = 0; i < blk.rows.length; i++) {
        b.write(blk.off.contains(i) ? '<tr class="off">' : '<tr>');
        for (final cell in blk.rows[i]) {
          b.write('<td>${escapeHtml(cell)}</td>');
        }
        b.writeln('</tr>');
      }
      b.writeln('</tbody></table></div>');
    case DocCode():
      if (blk.label != null) {
        b.writeln('<div class="label">${escapeHtml(blk.label!)}</div>');
      }
      final lang = blk.lang.isEmpty
          ? ''
          : ' class="language-${escapeHtml(blk.lang)}"';
      b.writeln('<pre><code$lang>${escapeHtml(blk.text)}</code></pre>');
    case DocDetails():
      b.writeln(
        '<details class="script"><summary>${escapeHtml(blk.summary)}</summary>'
        '<pre><code>${escapeHtml(blk.text)}</code></pre></details>',
      );
    case DocSamples():
      b.writeln('<div class="label">Code samples</div>');
      b.writeln('<div class="samples">');
      for (final smp in blk.samples) {
        b.writeln(
          '<section class="sample" data-lang="${escapeHtml(smp.id)}">'
          '<h4 class="sample-title">${escapeHtml(smp.label)}</h4>'
          '<pre><code>${escapeHtml(smp.code)}</code></pre></section>',
        );
      }
      b.writeln('</div>');
      if (blk.note.isNotEmpty) {
        b.writeln('<p class="note">${escapeHtml(blk.note)}</p>');
      }
    case DocExampleTitle():
      b.writeln(
        '<div class="example">Example: <strong>${escapeHtml(blk.name)}</strong> '
        '<span class="status ${docStatusClass(blk.status)}">${blk.status}</span></div>',
      );
  }
}

const docCss = '''
:root{color-scheme:light dark;--bg:#ffffff;--fg:#1c2128;--dim:#586069;--line:#d8dee4;--card:#f6f8fa;--code:#f3f4f6;--accent:#0969da}
@media (prefers-color-scheme:dark){:root{--bg:#0e1116;--fg:#e6edf3;--dim:#9aa4af;--line:#2d333b;--card:#161b22;--code:#1a2029;--accent:#58a6ff}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.55 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
.wrap{display:flex;max-width:1240px;margin:0 auto}
nav.toc{position:sticky;top:0;align-self:flex-start;flex:0 0 290px;max-height:100vh;overflow:auto;padding:20px 14px;border-right:1px solid var(--line);font-size:13px}
nav.toc summary{font-weight:700;cursor:pointer;margin-bottom:8px}
nav.toc ul{list-style:none;margin:0;padding:0}
nav.toc li{margin:3px 0;overflow-wrap:anywhere}
nav.toc li.d1{padding-left:12px}nav.toc li.d2{padding-left:24px}nav.toc li.d3{padding-left:36px}nav.toc li.d4{padding-left:48px}
a{color:var(--accent);text-decoration:none}a:hover{text-decoration:underline}
main{flex:1;min-width:0;padding:24px 32px 64px}
h1{font-size:28px;margin:0 0 8px}
h2{font-size:21px;margin:36px 0 8px;padding-bottom:6px;border-bottom:1px solid var(--line)}
h3,h4,h5,h6{font-size:17px;margin:28px 0 6px}
h2,h3,h4,h5,h6{scroll-margin-top:12px}
.para{margin:6px 0;white-space:pre-wrap;overflow-wrap:anywhere}
.label{font-size:12px;font-weight:700;text-transform:uppercase;letter-spacing:.04em;color:var(--dim);margin:14px 0 4px}
code,pre{font:13px/1.45 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
code.url{background:var(--code);padding:4px 8px;border-radius:5px;overflow-wrap:anywhere}
pre{background:var(--code);border:1px solid var(--line);border-radius:6px;padding:12px;overflow:auto;margin:6px 0}
.tw{overflow-x:auto}
table{border-collapse:collapse;width:100%;font-size:13.5px}
th,td{border:1px solid var(--line);padding:6px 10px;text-align:left;vertical-align:top;overflow-wrap:anywhere}
th{background:var(--card);white-space:nowrap}
tr.off td{opacity:.5;text-decoration:line-through}
ul.facts{margin:4px 0;padding-left:20px}
.badge{display:inline-block;min-width:3.6em;padding:1px 7px;border-radius:5px;font:700 11.5px/1.6 ui-monospace,Menlo,Consolas,monospace;text-align:center;color:#fff;vertical-align:baseline}
.m-get{background:#1a7f37}.m-post{background:#b35900}.m-put{background:#0969da}.m-patch{background:#8250df}.m-delete{background:#cf222e}.m-query{background:#0a7d82}.m-other{background:#57606a}
.example{margin:20px 0 4px;padding:8px 12px;background:var(--card);border-left:3px solid var(--accent);border-radius:4px}
.status{font:700 12px ui-monospace,Menlo,Consolas,monospace;padding:1px 7px;border-radius:5px;color:#fff;margin-left:6px}
.s-ok{background:#1a7f37}.s-redirect{background:#0969da}.s-client{background:#b35900}.s-server{background:#cf222e}.s-other{background:#57606a}
details.script{margin:8px 0}details.script summary{cursor:pointer;color:var(--dim);font-size:13px}
footer{margin-top:48px;padding-top:12px;border-top:1px solid var(--line);color:var(--dim);font-size:12.5px}
.search{margin:0 0 12px}
.search input{width:100%;font:inherit;font-size:14px;padding:7px 10px;border:1px solid var(--line);border-radius:6px;background:var(--bg);color:var(--fg)}
.search input:focus{outline:2px solid var(--accent);outline-offset:0}
.results{list-style:none;margin:6px 0 0;padding:0;border:1px solid var(--line);border-radius:6px;background:var(--card);max-height:60vh;overflow:auto}
.results[hidden]{display:none}
.results li a{display:block;padding:7px 10px;border-bottom:1px solid var(--line);color:var(--fg);overflow-wrap:anywhere}
.results li:last-child a{border-bottom:0}
.results li a:hover,.results li a:focus{background:var(--code);text-decoration:none;outline:none}
.results .r-url{display:block;font:12px ui-monospace,Menlo,Consolas,monospace;color:var(--dim)}
.results .r-none{padding:8px 10px;color:var(--dim)}
.samples .sample-title{margin:10px 0 4px;font-size:13px;color:var(--dim)}
.js .samples .sample-title{display:none}
.js .samples .sample{display:none}
.js .samples .sample.on{display:block}
.tabs{display:flex;flex-wrap:wrap;gap:4px;align-items:center;margin:6px 0 0}
.tabs button{font:inherit;font-size:12.5px;padding:4px 10px;border:1px solid var(--line);border-radius:6px 6px 0 0;background:var(--card);color:var(--dim);cursor:pointer}
.tabs button[aria-selected=true]{background:var(--code);color:var(--fg);border-bottom-color:var(--code);font-weight:700}
.tabs .copy{margin-left:auto;border-radius:6px}
.samples pre{margin-top:0;border-top-left-radius:0}
.note{color:var(--dim);font-size:13px;margin:4px 0}
.crumbs{font-size:13px;color:var(--dim);margin:0 0 10px;overflow-wrap:anywhere}
.crumbs a{color:var(--dim)}
.skip{position:absolute;left:-999px;top:0;background:var(--bg);padding:8px;z-index:9}
.skip:focus{left:8px;top:8px}
nav.toc ul.tree ul{margin-left:6px;padding-left:10px;border-left:1px solid var(--line)}
nav.toc .tree a[aria-current=page]{font-weight:700;color:var(--fg)}
nav.toc .tree .badge{min-width:0;padding:0 5px;font-size:10px;margin-right:4px}
nav.toc .brand{font-weight:700;font-size:15px;margin:0 0 10px;overflow-wrap:anywhere}
nav.toc details.sub>summary{font-weight:400;margin:3px 0;list-style-position:inside}
ul.kids{list-style:none;padding:0;margin:8px 0}
ul.kids li{padding:6px 0;border-bottom:1px solid var(--line);overflow-wrap:anywhere}
body{overflow-wrap:break-word}
@media (max-width:820px){.wrap{display:block}nav.toc{position:static;max-height:none;border-right:0;border-bottom:1px solid var(--line);padding:16px}main{padding:16px}h1{font-size:23px}}
@media print{nav.toc,.search,.tabs,.skip{display:none}main{padding:0}pre{white-space:pre-wrap}.js .samples .sample{display:none}.js .samples .sample.on{display:block}body{background:#fff;color:#000}}
''';

/// The search box shown above the contents.
const docSearchBox =
    '<div class="search"><input id="q" type="search" autocomplete="off" '
    'placeholder="Search (press /)" aria-label="Search the documentation">'
    '<ul id="results" class="results" hidden></ul></div>';

/// [entries] as JSON that is safe inside a `<script>` element: `<`, `>`, `&`
/// and the line separators are written as `\\uXXXX` escapes, so the text can
/// never close the element or open a tag. Read it back with `JSON.parse`;
/// strings are shown with `textContent`.
String docIndexJson(List<DocIndexEntry> entries) =>
    safeScriptJson([for (final e in entries) e.toJson()]);

/// [value] as JSON with the characters that matter inside an HTML `<script>`
/// escaped.
String safeScriptJson(Object? value) => jsonEncode(value)
    .replaceAll('<', r'\u003c')
    .replaceAll('>', r'\u003e')
    .replaceAll('&', r'\u0026')
    .replaceAll('\u2028', r'\u2028')
    .replaceAll('\u2029', r'\u2029');

/// The small script of the docs: code sample tabs, copy buttons and search.
/// It builds elements with `textContent` and never assigns HTML.
const docJs = r'''
(function () {
  'use strict';
  var root = document.documentElement;
  root.classList.add('js');
  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }

  // ---- code samples: tabs and a copy button ----
  var KEY = 'awdocs.lang';
  var wanted = null;
  try { wanted = localStorage.getItem(KEY); } catch (e) {}
  var groups = [];
  function copyText(text, btn) {
    function done(ok) {
      btn.textContent = ok ? 'Copied' : 'Press Ctrl+C';
      setTimeout(function () { btn.textContent = 'Copy'; }, 1500);
    }
    function fallback() {
      var t = document.createElement('textarea');
      t.value = text;
      t.setAttribute('readonly', '');
      t.style.position = 'fixed';
      t.style.opacity = '0';
      document.body.appendChild(t);
      t.select();
      var ok = false;
      try { ok = document.execCommand('copy'); } catch (e) {}
      document.body.removeChild(t);
      done(ok);
    }
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(function () { done(true); }, fallback);
    } else {
      fallback();
    }
  }
  function select(group, lang, remember) {
    var secs = group.secs, picked = false;
    for (var i = 0; i < secs.length; i++) {
      if (secs[i].getAttribute('data-lang') === lang) picked = true;
    }
    if (!picked) lang = secs[0].getAttribute('data-lang');
    for (var j = 0; j < secs.length; j++) {
      var on = secs[j].getAttribute('data-lang') === lang;
      secs[j].classList.toggle('on', on);
      group.tabs[j].setAttribute('aria-selected', on ? 'true' : 'false');
    }
    group.lang = lang;
    if (remember) {
      wanted = lang;
      try { localStorage.setItem(KEY, lang); } catch (e) {}
      groups.forEach(function (g) { if (g !== group) select(g, lang, false); });
    }
  }
  document.querySelectorAll('.samples').forEach(function (box) {
    var secs = Array.prototype.slice.call(box.querySelectorAll('.sample'));
    if (!secs.length) return;
    var bar = el('div', 'tabs');
    bar.setAttribute('role', 'tablist');
    var group = { secs: secs, tabs: [], lang: '' };
    secs.forEach(function (sec) {
      var title = sec.querySelector('.sample-title');
      var b = el('button', null, title ? title.textContent : '');
      b.type = 'button';
      b.setAttribute('role', 'tab');
      b.addEventListener('click', function () {
        select(group, sec.getAttribute('data-lang'), true);
      });
      group.tabs.push(b);
      bar.appendChild(b);
    });
    var copy = el('button', 'copy', 'Copy');
    copy.type = 'button';
    copy.addEventListener('click', function () {
      var on = box.querySelector('.sample.on code');
      if (on) copyText(on.textContent, copy);
    });
    bar.appendChild(copy);
    box.insertBefore(bar, box.firstChild);
    groups.push(group);
    select(group, wanted || secs[0].getAttribute('data-lang'), false);
  });

  // ---- search ----
  var q = document.getElementById('q');
  var list = document.getElementById('results');
  var data = window.DOCS_INDEX;
  var tag = document.getElementById('docs-index');
  if (!data && tag) {
    try { data = JSON.parse(tag.textContent); } catch (e) { data = null; }
  }
  if (!q || !list || !Array.isArray(data)) return;
  var SAFE = /^[A-Za-z0-9_.#-]+$/;
  function hay(e) {
    return ((e.t || '') + ' ' + (e.b || '') + ' ' + (e.u || '') + ' ' + (e.f || '') + ' ' + (e.d || '')).toLowerCase();
  }
  var hays = data.map(hay);
  function run() {
    var terms = q.value.toLowerCase().split(/\s+/).filter(Boolean);
    list.textContent = '';
    if (!terms.length) { list.hidden = true; return; }
    var hits = [];
    for (var i = 0; i < data.length; i++) {
      var e = data[i], h = hays[i], score = 0, ok = true;
      if (typeof e.h !== 'string' || !SAFE.test(e.h)) continue;
      for (var k = 0; k < terms.length; k++) {
        if (h.indexOf(terms[k]) < 0) { ok = false; break; }
        score += (e.t || '').toLowerCase().indexOf(terms[k]) >= 0 ? 3 : 1;
      }
      if (ok) hits.push({ e: e, s: score, i: i });
    }
    hits.sort(function (a, b) { return b.s - a.s || a.i - b.i; });
    hits.slice(0, 40).forEach(function (hit) {
      var li = el('li');
      var a = el('a');
      a.setAttribute('href', hit.e.h);
      if (hit.e.b) a.appendChild(el('span', 'badge m-other', hit.e.b));
      a.appendChild(el('span', null, (hit.e.b ? ' ' : '') + (hit.e.t || '')));
      if (hit.e.u) a.appendChild(el('span', 'r-url', hit.e.u));
      li.appendChild(a);
      list.appendChild(li);
    });
    if (!hits.length) list.appendChild(el('li', 'r-none', 'Nothing found'));
    list.hidden = false;
  }
  q.addEventListener('input', run);
  q.addEventListener('keydown', function (ev) {
    if (ev.key === 'Escape') { q.value = ''; run(); q.blur(); }
    else if (ev.key === 'ArrowDown') {
      var first = list.querySelector('a');
      if (first) { first.focus(); ev.preventDefault(); }
    } else if (ev.key === 'Enter') {
      var f = list.querySelector('a');
      if (f) f.click();
    }
  });
  list.addEventListener('keydown', function (ev) {
    var a = document.activeElement;
    if (!a || a.tagName !== 'A') return;
    var li = a.parentNode, to = null;
    if (ev.key === 'ArrowDown') to = li.nextSibling;
    else if (ev.key === 'ArrowUp') to = li.previousSibling;
    else if (ev.key === 'Escape') { q.focus(); return; }
    else return;
    ev.preventDefault();
    if (to && to.querySelector) { var t = to.querySelector('a'); if (t) t.focus(); }
    else if (ev.key === 'ArrowUp') q.focus();
  });
  list.addEventListener('click', function () { setTimeout(function () { list.hidden = true; }, 0); });
  document.addEventListener('keydown', function (ev) {
    if (ev.key !== '/' || ev.ctrlKey || ev.metaKey || ev.altKey) return;
    var t = ev.target, tn = t && t.tagName;
    if (tn === 'INPUT' || tn === 'TEXTAREA' || tn === 'SELECT' || (t && t.isContentEditable)) return;
    ev.preventDefault();
    q.focus();
    q.select();
  });
  // A narrow screen starts with the menu folded away.
  var menu = document.querySelector('nav.toc details');
  if (menu && window.matchMedia && window.matchMedia('(max-width: 820px)').matches) {
    menu.removeAttribute('open');
  }
})();
''';

// ---------------------------------------------------------------------------
// Markdown
// ---------------------------------------------------------------------------

/// Text safe to put in a Markdown line: formatting characters and angle
/// brackets are escaped, newlines flattened. (These helpers are shared with
/// the single-request document of `doc_export.dart`.)
String mdText(String s) => s
    .replaceAll(RegExp(r'\r?\n'), ' ')
    .replaceAllMapped(RegExp(r'[\\`*_\[\]<>|]'), (m) => '\\${m[0]}');

/// Free text that is Markdown already (descriptions). Only `<` is escaped,
/// so raw HTML in it stays inert.
String _mdBody(String s) => s.replaceAll('<', r'\<');

/// [mdText] for one cell of a Markdown table.
String mdCell(String s) => mdText(s).replaceAll('\\|', r'\|');

/// A fenced block; the fence is longer than any run of backticks inside.
String mdFence(String text, String lang) {
  var longest = 0;
  for (final m in RegExp('`+').allMatches(text)) {
    if (m.end - m.start > longest) longest = m.end - m.start;
  }
  final fence = '`' * (longest < 3 ? 3 : longest + 1);
  return '$fence$lang\n$text\n$fence';
}

/// An inline code span that survives backticks inside.
String mdCode(String s) {
  final flat = s.replaceAll(RegExp(r'\r?\n'), ' ');
  var longest = 0;
  for (final m in RegExp('`+').allMatches(flat)) {
    if (m.end - m.start > longest) longest = m.end - m.start;
  }
  final tick = '`' * (longest + 1);
  final text = flat.trim();
  // CommonMark strips one space at each end, so pad only when a backtick
  // touches the delimiter.
  final pad = text.startsWith('`') || text.endsWith('`') ? ' ' : '';
  return '$tick$pad$text$pad$tick';
}

String _renderMarkdown(DocPage doc, DateTime? generatedAt) {
  final b = StringBuffer();
  // Table of contents first, so the document opens with it.
  final headings = [
    for (final blk in doc.blocks)
      if (blk is DocHeading && blk.level > 1) blk,
  ];
  final first = doc.blocks.first as DocHeading;
  b.writeln('# ${mdText(first.text)}\n');
  var i = 1;
  // The description and collection-level blocks come before the first
  // folder or request heading; keep them above the contents list.
  while (i < doc.blocks.length && doc.blocks[i] is! DocHeading) {
    _mdBlock(b, doc.blocks[i], true);
    i++;
  }
  if (headings.isNotEmpty) {
    b.writeln('## Contents\n');
    for (final h in headings) {
      final indent = '  ' * (h.level - 2);
      final badge = h.badge == null ? '' : '${mdCode(h.badge!)} ';
      b.writeln('$indent- $badge[${mdText(h.text)}](#${h.anchor})');
    }
    b.writeln();
  }
  for (; i < doc.blocks.length; i++) {
    _mdBlock(b, doc.blocks[i], false);
  }
  final stamp = (generatedAt ?? DateTime.now()).toString().substring(0, 16);
  b.writeln(
    '---\n${doc.requestCount} request${doc.requestCount == 1 ? '' : 's'} · '
    'generated by ApiWorkbench on $stamp',
  );
  return b.toString();
}

void _mdBlock(StringBuffer b, DocBlock blk, bool intro) {
  switch (blk) {
    case DocHeading():
      final badge = blk.badge == null ? '' : '${mdCode(blk.badge!)} ';
      b.writeln(
        '\n${'#' * blk.level} <a id="${blk.anchor}"></a>$badge${mdText(blk.text)}\n',
      );
    case DocPara():
      final label = blk.label == null ? '' : '**${mdText(blk.label!)}:** ';
      b.writeln(
        '$label${blk.label == null ? _mdBody(blk.text) : mdText(blk.text)}\n',
      );
    case DocBullets():
      if (blk.label != null) b.writeln('**${mdText(blk.label!)}**\n');
      for (final i in blk.items) {
        b.writeln('- ${mdText(i)}');
      }
      b.writeln();
    case DocUrl():
      b.writeln('${mdCode(blk.text)}\n');
    case DocTable():
      b.writeln('**${mdText(blk.label)}**\n');
      b.writeln('| ${blk.columns.map(mdCell).join(' | ')} |');
      b.writeln('|${' --- |' * blk.columns.length}');
      for (var i = 0; i < blk.rows.length; i++) {
        final cells = [
          for (var k = 0; k < blk.rows[i].length; k++)
            k == 0 && blk.off.contains(i)
                ? '${mdCell(blk.rows[i][k])} _(disabled)_'
                : mdCell(blk.rows[i][k]),
        ];
        b.writeln('| ${cells.join(' | ')} |');
      }
      b.writeln();
    case DocCode():
      if (blk.label != null) b.writeln('**${mdText(blk.label!)}**\n');
      b.writeln('${mdFence(blk.text, blk.lang)}\n');
    case DocDetails():
      b.writeln('<details><summary>${_mdSummary(blk.summary)}</summary>\n');
      b.writeln('${mdFence(blk.text, 'js')}\n');
      b.writeln('</details>\n');
    case DocSamples():
      b.writeln('**Code samples**\n');
      for (final smp in blk.samples) {
        b.writeln('<details><summary>${_mdSummary(smp.label)}</summary>\n');
        b.writeln('${mdFence(smp.code, '')}\n');
        b.writeln('</details>\n');
      }
      if (blk.note.isNotEmpty) b.writeln('${mdText(blk.note)}\n');
    case DocExampleTitle():
      b.writeln('\n**Example: ${mdText(blk.name)}** `${blk.status}`\n');
  }
}

String _mdSummary(String s) => escapeHtml(s);
