/// Checking a response against an OpenAPI document (issue #84): is the
/// status documented, is the content type one the operation returns, are
/// the required headers there, and does the body match the schema?
///
/// Pure Dart, no Flutter, so the command-line runner can use it too.
///
/// ```dart
/// final contract = OpenApiContract.parse(specText); // or (decodedDoc)
/// final result = contract.validateResponse(
///   method: 'GET',
///   url: 'https://api.example.com/v1/pets/42?expand=owner',
///   status: 200,
///   headers: {'Content-Type': 'application/json'},
///   body: '{"id": "42", "name": "Rex"}',
/// );
/// result.operation;            // 'GET /pets/{petId}'
/// result.violations.first;     // body.id: expected integer, got string
/// ```
///
/// Supported:
/// - OpenAPI 3.1 (JSON Schema 2020-12 subset), 3.0 (`nullable`, boolean
///   `exclusiveMinimum`/`exclusiveMaximum`, `$ref` siblings ignored) and
///   Swagger 2.0 (`schema` and `produces` on responses).
/// - Keywords: type (also a list), enum, const, required, properties,
///   patternProperties, additionalProperties, propertyNames,
///   min/maxProperties, dependentRequired, dependentSchemas, items,
///   prefixItems (and tuple `items`), min/maxItems, uniqueItems, contains,
///   min/maxContains, minimum, maximum, exclusiveMinimum, exclusiveMaximum,
///   multipleOf, minLength, maxLength, pattern, format (date-time, date,
///   time, email, uuid, uri, uri-reference, hostname, ipv4, ipv6, byte,
///   int32), allOf, anyOf, oneOf, not, if/then/else, `$ref` (recursive
///   included) and `discriminator` (with or without `mapping`, for
///   `oneOf`/`anyOf`).
/// - `nullable: true` is honoured in 3.1 documents too, which often still
///   carry it after a conversion. `writeOnly` properties are not required in
///   a response.
/// - Not supported: `$dynamicRef`, `$anchor`/`$id` lookups,
///   `unevaluatedProperties`/`unevaluatedItems` (ignored), XML bodies.
///
/// Compiled schemas, path templates and responses are cached on the
/// [OpenApiContract], so keep one per document (for a load test, one for
/// the whole run).
library;

import 'dart:collection';
import 'dart:convert';

import 'openapi_import.dart' show decodeJsonOrYaml;

/// What kind of problem a [ContractViolation] is.
enum ContractViolationKind {
  /// No path and method in the document match the request.
  unknownOperation,

  /// The status code is not among the operation's responses (and there is
  /// no `default`).
  undocumentedStatus,

  /// The content type is missing or not one the response documents.
  contentType,

  /// A header the response marks `required` is missing.
  missingHeader,

  /// A header's value does not match its schema.
  header,

  /// The content type says JSON, but the body is not.
  invalidJson,

  /// The body does not match its schema.
  body,

  /// The document itself has a problem (a `$ref` to nothing, a pattern that
  /// is not a regular expression), so part of it could not be checked.
  specError,
}

/// One way the response differs from the document.
class ContractViolation {
  const ContractViolation(this.kind, this.path, this.message);

  final ContractViolationKind kind;

  /// Where: `body.items[3].price`, `headers.X-Rate-Limit`, `status`,
  /// `request`.
  final String path;

  /// What, e.g. `expected number, got string`.
  final String message;

  Map<String, String> toJson() => {
    'kind': kind.name,
    'path': path,
    'message': message,
  };

  @override
  String toString() => '$path: $message';
}

/// The outcome of [OpenApiContract.validateResponse].
class ContractResult {
  const ContractResult({
    this.operation,
    this.response,
    this.mediaType,
    this.violations = const [],
    this.truncated = false,
  });

  /// The operation the request matched, e.g. `GET /pets/{petId}`; null when
  /// none did (then [violations] says so).
  final String? operation;

  /// The `responses` key used: `200`, `2XX` or `default`.
  final String? response;

  /// The `content` key used, e.g. `application/json`.
  final String? mediaType;
  final List<ContractViolation> violations;

  /// More violations were found than were kept.
  final bool truncated;

  /// Whether an operation in the document matched.
  bool get matched => operation != null;

  /// Matched, and nothing is wrong.
  bool get ok => matched && violations.isEmpty;
}

/// An operation a request maps to.
class ContractOperation {
  const ContractOperation(this.method, this.path, this.pathParams);

  /// Upper case, e.g. `GET`.
  final String method;

  /// The path template as the document writes it, e.g. `/pets/{petId}`.
  final String path;

  /// Path parameter values taken from the URL, still percent-encoded.
  final Map<String, String> pathParams;

  @override
  String toString() => '$method $path';
}

/// Pass as [OpenApiContract.validateResponse]'s `decodedBody` when the body
/// has not been decoded (the default).
const Object notDecoded = _NotDecoded();

class _NotDecoded {
  const _NotDecoded();
}

/// An OpenAPI 3.x or Swagger 2.0 document, ready to check responses
/// against. Reuse one instance: what it compiles is cached.
class OpenApiContract {
  /// [document] is the decoded document (maps and lists), for example
  /// `SpecBundle.document` from `openapi_fetch.dart` when it has references
  /// to other files. Throws [FormatException] when it is not an OpenAPI or
  /// Swagger document.
  OpenApiContract(Object? document)
    : doc = document is Map
          ? document
          : throw const FormatException('Not an OpenAPI or Swagger document.') {
    final openapi = doc['openapi'];
    final swagger = doc['swagger'];
    if (openapi != null && '$openapi'.startsWith('3')) {
      v2 = false;
      v30 = '$openapi'.startsWith('3.0');
    } else if (swagger != null && '$swagger'.startsWith('2')) {
      v2 = true;
      v30 = true;
    } else {
      throw const FormatException(
        'Not an OpenAPI 3 or Swagger 2 document: it has no "openapi" or '
        '"swagger" version.',
      );
    }
    _schemas = _Compiler(doc, siblingsApply: !v30, v2: v2);
    _compilePaths();
  }

  /// [OpenApiContract] for JSON or YAML text.
  factory OpenApiContract.parse(String text) =>
      OpenApiContract(decodeJsonOrYaml(text));

  final Map doc;

  /// Swagger 2.0.
  late final bool v2;

  /// OpenAPI 3.0 (or Swagger 2.0) schema rules; false for 3.1 and later.
  late final bool v30;

  late final _Compiler _schemas;
  final _paths = <_PathTemplate>[];
  final _bases = <RegExp>[];
  final _opCache = <String, _OpMatch?>{};
  final _responseCache = HashMap<Map, _ResponseSpec>.identity();
  static const _opCacheSize = 1024;

  // ---- operations ----------------------------------------------------------

  void _compilePaths() {
    final paths = doc['paths'];
    if (paths is Map) {
      for (final e in paths.entries) {
        final key = '${e.key}';
        if (key.startsWith('x-')) continue;
        final item = _schemas.deref(e.value);
        if (item == null) continue;
        _paths.add(_PathTemplate(key.startsWith('/') ? key : '/$key', item));
      }
    }
    // Server base paths, longest first: /v1 of https://api.test/v1.
    final bases = <String>{};
    if (v2) {
      final b = doc['basePath'];
      if (b is String) bases.add(b);
    } else {
      final servers = doc['servers'];
      if (servers is List) {
        for (final s in servers) {
          if (s is! Map || s['url'] is! String) continue;
          final url = s['url'] as String;
          final at = url.indexOf('://');
          final path = at < 0
              ? url
              : (url.indexOf('/', at + 3) < 0
                    ? ''
                    : url.substring(url.indexOf('/', at + 3)));
          bases.add(path);
        }
      }
    }
    final sorted = [
      for (final b in bases.map(_trimSlash))
        if (b.isNotEmpty && b != '/') b,
    ]..sort((a, b) => b.length.compareTo(a.length));
    for (final b in sorted) {
      _bases.add(RegExp('^${_templateRegex(b).$1}(?=/|\$)'));
    }
  }

  static String _trimSlash(String s) {
    var out = s.trim();
    while (out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  /// The operation [method] and [url] (a full URL or just its path; the
  /// query and fragment are ignored) map to, or null when none does. A
  /// server's base path (`/v1` of `https://api.test/v1`) may be part of the
  /// URL or not. Literal segments win over templated ones, so `/pets/mine`
  /// matches `/pets/mine` before `/pets/{id}`. HEAD falls back to the GET
  /// operation when the path has no HEAD of its own.
  ContractOperation? findOperation(String method, String url) {
    final m = _match(method, url);
    return m?.op == null ? null : m!.operation;
  }

  _OpMatch? _match(String method, String url) {
    final verb = method.toLowerCase();
    final path = _pathOf(url);
    final key = '$verb $path';
    if (_opCache.containsKey(key)) {
      final hit = _opCache.remove(key);
      _opCache[key] = hit;
      return hit;
    }
    final found = _find(verb, path);
    _opCache[key] = found;
    if (_opCache.length > _opCacheSize) _opCache.remove(_opCache.keys.first);
    return found;
  }

  static String _pathOf(String url) {
    var u = url.trim();
    final scheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*://[^/?#]*').firstMatch(u);
    if (scheme != null) u = u.substring(scheme.end);
    final cut = u.indexOf(RegExp('[?#]'));
    if (cut >= 0) u = u.substring(0, cut);
    if (!u.startsWith('/')) u = '/$u';
    return u;
  }

  _OpMatch? _find(String verb, String path) {
    final candidates = <String>[];
    for (final base in _bases) {
      final m = base.firstMatch(path);
      if (m != null) candidates.add(path.substring(m.end));
    }
    candidates.add(path);
    if (path.length > 1 && path.endsWith('/')) {
      candidates.add(path.substring(0, path.length - 1));
    }
    for (var c in candidates) {
      if (c.isEmpty) c = '/';
      _PathTemplate? best;
      Map<String, String>? params;
      for (final t in _paths) {
        final got = t.match(c);
        if (got == null) continue;
        if (best == null ||
            t.literal > best.literal ||
            (t.literal == best.literal && t.names.length < best.names.length)) {
          best = t;
          params = got;
        }
      }
      if (best != null) {
        var method = verb;
        var op = _schemas.deref(best.item[verb]);
        if (op == null && verb == 'head') {
          // HEAD is GET without the body; most documents only list GET.
          method = 'get';
          op = _schemas.deref(best.item['get']);
        }
        return _OpMatch(
          ContractOperation(method.toUpperCase(), best.template, params!),
          op,
          best.item,
        );
      }
    }
    return null;
  }

  // ---- responses -----------------------------------------------------------

  /// Checks a response to [method] [url] (a full URL or a path; see
  /// [findOperation]) against the document.
  ///
  /// The content type is [contentType], else the `Content-Type` in
  /// [headers] (names match in any case). The body is [decodedBody] when
  /// given (a value already decoded from JSON, which saves decoding it
  /// again), else [body] as text. At most [maxViolations] are kept.
  ContractResult validateResponse({
    required String method,
    required String url,
    required int status,
    Map<String, String> headers = const {},
    String? contentType,
    String? body,
    Object? decodedBody = notDecoded,
    int maxViolations = 50,
  }) {
    final run = _Run(maxViolations, response: true);
    final match = _match(method, url);
    if (match == null || match.op == null) {
      final verb = method.toUpperCase();
      run.add(
        ContractViolationKind.unknownOperation,
        const _Path('request'),
        match == null
            ? 'no path in the document matches $verb ${_pathOf(url)}'
            : '$verb is not documented for ${match.operation.path}',
      );
      return ContractResult(violations: run.out);
    }
    final opName = '${match.operation}';
    final picked = _pickResponse(match.op!, status);
    if (picked == null) {
      final documented = _map(_schemas.deref(match.op!['responses']));
      run.add(
        ContractViolationKind.undocumentedStatus,
        const _Path('status'),
        'status $status is not documented for $opName'
        '${documented.isEmpty ? '' : ' (documented: ${documented.keys.join(', ')})'}',
      );
      return ContractResult(operation: opName, violations: run.out);
    }
    final (responseKey, responseMap) = picked;
    final spec = _responseCache[responseMap] ??= _ResponseSpec.compile(
      this,
      match.op!,
      responseMap,
    );

    final lower = <String, String>{
      for (final e in headers.entries) e.key.toLowerCase(): e.value,
    };

    // Headers.
    for (final h in spec.headers) {
      final value = lower[h.name.toLowerCase()];
      if (value == null) {
        if (h.required) {
          run.add(
            ContractViolationKind.missingHeader,
            _Path('headers.${h.name}'),
            'required header is missing',
          );
        }
        continue;
      }
      if (h.schema != null) {
        run.kind = ContractViolationKind.header;
        _schemas.check(
          h.schema!,
          _coerce(value, h.schema!),
          _Path('headers.${h.name}'),
          run,
        );
        run.kind = ContractViolationKind.body;
      }
    }

    // Content type and body.
    final skipBody = method.toUpperCase() == 'HEAD';
    final given = (contentType ?? lower['content-type'])?.trim();
    final hasBody =
        !identical(decodedBody, notDecoded) || (body ?? '').isNotEmpty;
    String? mediaKey;
    _Schema? schema;
    if (spec.content.isNotEmpty && !skipBody) {
      final base = given == null || given.isEmpty
          ? null
          : given.split(';').first.trim().toLowerCase();
      if (base == null) {
        if (hasBody) {
          run.add(
            ContractViolationKind.contentType,
            const _Path('headers.Content-Type'),
            'missing; expected ${spec.content.keys.join(' or ')}',
          );
        }
        if (spec.content.length == 1) mediaKey = spec.content.keys.single;
      } else {
        mediaKey = _matchMedia(spec.content.keys, base);
        if (mediaKey == null) {
          run.add(
            ContractViolationKind.contentType,
            const _Path('headers.Content-Type'),
            '$base is not documented for $status (documented: '
            '${spec.content.keys.join(', ')})',
          );
        }
      }
      if (mediaKey != null) schema = spec.content[mediaKey];
      if (mediaKey != null && !hasBody) {
        run.add(
          ContractViolationKind.body,
          const _Path('body'),
          'expected a $mediaKey body, got none',
        );
      } else if (mediaKey != null && schema != null) {
        final mode = base ?? mediaKey.toLowerCase();
        if (_isJson(mode)) {
          Object? value = decodedBody;
          var ok = true;
          if (identical(value, notDecoded)) {
            try {
              value = jsonDecode(body ?? '');
            } on FormatException catch (e) {
              ok = false;
              run.add(
                ContractViolationKind.invalidJson,
                const _Path('body'),
                'not valid JSON (${e.message})',
              );
            }
          }
          if (ok) _schemas.check(schema, value, const _Path('body'), run);
        } else if (mode.startsWith('text/')) {
          final text = identical(decodedBody, notDecoded)
              ? (body ?? '')
              : '$decodedBody';
          _schemas.check(
            schema,
            _coerce(text, schema),
            const _Path('body'),
            run,
          );
        }
        // Other media types (XML, binary, ...) are not checked further.
      }
    }
    return ContractResult(
      operation: opName,
      response: responseKey,
      mediaType: mediaKey,
      violations: run.out,
      truncated: run.truncated,
    );
  }

  /// Checks [value] against [schema] (a schema object from this document;
  /// its `$ref`s resolve here). [path] starts the violation paths. With
  /// [response] true, `writeOnly` properties are not required; with false,
  /// `readOnly` ones are not.
  List<ContractViolation> validateValue(
    Object? value,
    Object? schema, {
    String path = 'body',
    bool response = true,
    int maxViolations = 50,
  }) {
    final run = _Run(maxViolations, response: response);
    _schemas.check(_schemas.compile(schema), value, _Path(path), run);
    return run.out;
  }

  /// The response for [status]: an exact code, then a range (`2XX`), then
  /// `default`.
  (String, Map)? _pickResponse(Map op, int status) {
    final responses = _map(_schemas.deref(op['responses']));
    Map? get(String k) => _schemas.deref(responses[k]);
    final exact = get('$status');
    if (exact != null) return ('$status', exact);
    final range = '${status ~/ 100}XX';
    for (final k in responses.keys) {
      if ('$k'.toUpperCase() == range) {
        final r = get('$k');
        if (r != null) return (range, r);
      }
    }
    final d = get('default');
    return d == null ? null : ('default', d);
  }

  /// The `content` key that [base] (a media type without parameters)
  /// matches: the same type, then one with a wildcard (`application/*`,
  /// `application/*+json`), then `*/*`.
  static String? _matchMedia(Iterable<String> keys, String base) {
    String? best;
    var bestScore = -1;
    final slash = base.indexOf('/');
    final type = slash < 0 ? base : base.substring(0, slash);
    final sub = slash < 0 ? '' : base.substring(slash + 1);
    for (final k in keys) {
      final kb = k.split(';').first.trim().toLowerCase();
      if (kb == base) return k;
      final ks = kb.indexOf('/');
      final kt = ks < 0 ? kb : kb.substring(0, ks);
      final ksub = ks < 0 ? '*' : kb.substring(ks + 1);
      if (!_glob(kt, type) || !_glob(ksub, sub)) continue;
      final score = (kt == '*' ? 0 : 2) + (ksub == '*' ? 0 : 1);
      if (score > bestScore) {
        bestScore = score;
        best = k;
      }
    }
    return best;
  }

  static bool _glob(String pattern, String s) {
    if (pattern == '*') return true;
    if (!pattern.contains('*')) return pattern == s;
    final parts = pattern.split('*');
    return RegExp('^${parts.map(RegExp.escape).join('.*')}\$').hasMatch(s);
  }

  static bool _isJson(String mediaType) {
    final t = mediaType.split(';').first.trim().toLowerCase();
    return t == 'application/json' ||
        t.endsWith('+json') ||
        t.endsWith('/json') ||
        t == '*/*' ||
        t == 'application/*';
  }

  /// A header or text body value as the type its schema asks for, so `"5"`
  /// can be checked as an integer.
  Object? _coerce(String value, _Schema schema) {
    final s = _schemas.resolved(schema);
    final types = s?.types;
    if (types == null || types.contains('string')) return value;
    final v = value.trim();
    if (types.contains('integer')) {
      final i = int.tryParse(v);
      if (i != null) return i;
    }
    if (types.contains('number')) {
      final n = num.tryParse(v);
      if (n != null) return n;
    }
    if (types.contains('boolean') && (v == 'true' || v == 'false')) {
      return v == 'true';
    }
    if (types.contains('array')) {
      final item = s!.items;
      return [
        for (final part in v.split(','))
          item == null ? part.trim() : _coerce(part.trim(), item),
      ];
    }
    return value;
  }
}

Map _map(Object? v) => v is Map ? v : const {};

class _OpMatch {
  _OpMatch(this.operation, this.op, this.item);
  final ContractOperation operation;

  /// The operation object; null when the path has no such method.
  final Map? op;
  final Map item;
}

/// `/pets/{id}.json` as a regular expression, its parameter names and how
/// many literal characters it has.
(String, List<String>, int) _templateRegex(String t) {
  final names = <String>[];
  var literal = 0;
  final b = StringBuffer();
  var i = 0;
  for (final m in RegExp(r'\{([^{}/]+)\}').allMatches(t)) {
    final lit = t.substring(i, m.start);
    b
      ..write(RegExp.escape(lit))
      ..write('([^/]+)');
    literal += lit.length;
    names.add(m.group(1)!);
    i = m.end;
  }
  final rest = t.substring(i);
  b.write(RegExp.escape(rest));
  literal += rest.length;
  return (b.toString(), names, literal);
}

class _PathTemplate {
  _PathTemplate(this.template, this.item) {
    final (re, n, lit) = _templateRegex(template);
    regex = RegExp('^$re\$');
    names = n;
    literal = lit;
  }

  final String template;
  final Map item;
  late final RegExp regex;
  late final List<String> names;
  late final int literal;

  Map<String, String>? match(String path) {
    final m = regex.firstMatch(path);
    if (m == null) return null;
    return {for (var i = 0; i < names.length; i++) names[i]: m.group(i + 1)!};
  }
}

class _HeaderSpec {
  _HeaderSpec(this.name, this.required, this.schema);
  final String name;
  final bool required;
  final _Schema? schema;
}

/// One response object, compiled: media type → body schema, and headers.
class _ResponseSpec {
  _ResponseSpec(this.content, this.headers);

  /// Media type → schema (null when the media type has none).
  final Map<String, _Schema?> content;
  final List<_HeaderSpec> headers;

  static _ResponseSpec compile(OpenApiContract c, Map op, Map response) {
    final s = c._schemas;
    final content = <String, _Schema?>{};
    if (c.v2) {
      if (response['schema'] != null) {
        final produces = op['produces'] is List
            ? op['produces'] as List
            : (c.doc['produces'] is List ? c.doc['produces'] as List : null);
        final schema = s.compile(response['schema']);
        for (final t in produces ?? const ['application/json']) {
          content['$t'] = schema;
        }
      }
    } else {
      for (final e in _map(response['content']).entries) {
        final media = _map(s.deref(e.value));
        content['${e.key}'] = media.containsKey('schema')
            ? s.compile(media['schema'])
            : null;
      }
    }
    final headers = <_HeaderSpec>[];
    for (final e in _map(response['headers']).entries) {
      final name = '${e.key}';
      if (name.toLowerCase() == 'content-type') continue;
      final h = s.deref(e.value);
      if (h == null) continue;
      Object? schema = h['schema'];
      if (schema == null && c.v2) schema = h;
      if (schema == null && h['content'] is Map) {
        final first = _map((h['content'] as Map).values.firstOrNull);
        schema = first['schema'];
      }
      headers.add(
        _HeaderSpec(
          name,
          h['required'] == true,
          schema == null ? null : s.compile(schema),
        ),
      );
    }
    return _ResponseSpec(content, headers);
  }
}

// ---- violations ---------------------------------------------------------------

/// A location in the checked value, rendered only when a violation needs
/// it.
class _Path {
  const _Path(this.name) : parent = null, key = null, index = null;
  const _Path._(this.parent, this.key, this.index) : name = null;

  final _Path? parent;
  final String? name;
  final String? key;
  final int? index;

  _Path prop(String k) => _Path._(this, k, null);
  _Path at(int i) => _Path._(this, null, i);

  static final _ident = RegExp(r'^[A-Za-z_$][A-Za-z0-9_$\-]*$');

  @override
  String toString() {
    final parts = <_Path>[];
    for (_Path? p = this; p != null; p = p.parent) {
      parts.add(p);
    }
    final b = StringBuffer();
    for (final p in parts.reversed) {
      if (p.name != null) {
        b.write(p.name);
      } else if (p.index != null) {
        b.write('[${p.index}]');
      } else if (_ident.hasMatch(p.key!)) {
        b.write('.${p.key}');
      } else {
        b.write('[${jsonEncode(p.key)}]');
      }
    }
    return b.toString();
  }
}

class _Run {
  _Run(this.max, {required this.response, this.top, this.verdictOnly = false});

  final int max;
  final bool response;
  final out = <ContractViolation>[];
  bool truncated = false;
  int depth = 0;

  /// Only whether there is a violation is read ([_Compiler.passes]), so
  /// nothing needs explaining.
  final bool verdictOnly;

  /// For a probe, the run the caller reads; null for that run itself.
  final _Run? top;

  /// The run the caller reads. A probe's findings are dropped or replayed
  /// by whoever made it, so what must never be lost is added here.
  _Run get root => top ?? this;

  /// The references being followed right now, shared by a run and its
  /// probes: the schema each one points at, then the value it is checked
  /// against (schema, value, schema, value, ...).
  List<Object?> get following => root._following;
  late final _following = <Object?>[];

  /// Problems with the document already reported in this run.
  final reported = HashSet<Object>.identity();

  /// The kind of a schema violation: body or header.
  ContractViolationKind kind = ContractViolationKind.body;

  bool get full => out.length >= max;

  void add(ContractViolationKind k, _Path path, String message) {
    if (out.length >= max) {
      truncated = true;
      return;
    }
    out.add(ContractViolation(k, '$path', message));
  }

  void fail(_Path path, String message) => add(kind, path, message);

  /// A run that only needs to know whether there is any violation, or
  /// (with a [limit] above one) the first few of them.
  _Run probe([int limit = 1]) =>
      _Run(limit, response: response, top: root, verdictOnly: limit == 1)
        ..depth = depth
        ..kind = kind
        ..reported.addAll(reported);
}

// ---- schemas ------------------------------------------------------------------

class _Compiler {
  _Compiler(this.doc, {required this.siblingsApply, required this.v2});

  final Map doc;

  /// 3.1: keywords next to a `$ref` apply too. 3.0 ignores them.
  final bool siblingsApply;
  final bool v2;

  final _byMap = HashMap<Map, _Schema>.identity();
  final _byRef = <String, _Ref>{};
  final _patterns = <String, RegExp?>{};

  static const _maxDepth = 400;

  _Schema compile(Object? s) {
    if (s is! Map) return s == false ? _Schema.nothing : _Schema.anything;
    return _byMap[s] ??= _Schema(this, s);
  }

  _Ref ref(String r) => _byRef[r] ??= _Ref(this, r);

  RegExp? pattern(String p) => _patterns.putIfAbsent(p, () {
    try {
      return RegExp(p, unicode: true);
    } on FormatException {
      try {
        return RegExp(p);
      } on FormatException {
        return null;
      }
    }
  });

  /// The value at a local reference (`#/components/schemas/Pet`), or null.
  Object? resolve(String ref) {
    if (!ref.startsWith('#')) return null;
    final pointer = ref.substring(1);
    if (pointer.isEmpty) return doc;
    if (!pointer.startsWith('/')) return null;
    Object? node = doc;
    for (final raw in pointer.substring(1).split('/')) {
      String seg;
      try {
        seg = Uri.decodeComponent(raw);
      } on ArgumentError {
        seg = raw;
      } on FormatException {
        // Escapes that are well formed but not UTF-8, such as %ff.
        seg = raw;
      }
      seg = seg.replaceAll('~1', '/').replaceAll('~0', '~');
      if (node is Map && node.containsKey(seg)) {
        node = node[seg];
      } else if (node is List) {
        final i = int.tryParse(seg);
        if (i == null || i < 0 || i >= node.length) return null;
        node = node[i];
      } else {
        return null;
      }
    }
    return node;
  }

  /// [node] with `$ref`s followed, or null when it is not a map or the
  /// chain is broken or loops. (For path items, responses, headers.)
  Map? deref(Object? node) {
    final seen = <String>{};
    var cur = node;
    for (var i = 0; i < 32; i++) {
      if (cur is! Map) return null;
      final r = cur[r'$ref'];
      if (r is! String) return cur;
      if (!seen.add(r)) return null;
      cur = resolve(r);
    }
    return null;
  }

  /// [s] with plain references followed, for reading its keywords.
  _Schema? resolved(_Schema s) {
    var cur = s;
    for (var i = 0; i < 32; i++) {
      final r = cur.ref;
      if (r == null || cur.hasOwn) return cur;
      final t = r.target;
      if (t == null) return null;
      cur = t;
    }
    return null;
  }

  void check(_Schema s, Object? v, _Path path, _Run run) {
    if (run.full) {
      run.truncated = true;
      return;
    }
    if (++run.depth > _maxDepth) {
      run.depth--;
      run.add(
        ContractViolationKind.specError,
        path,
        'nested too deeply to check',
      );
      return;
    }
    try {
      s.check(v, path, run);
    } finally {
      run.depth--;
    }
  }

  /// [check] for [target], the schema a reference points at.
  ///
  /// A schema can only lead back to itself through a reference. When it
  /// does so on the same value (Pet: oneOf [Cat], Cat: allOf [Pet, ...])
  /// the check would go round until the depth limit and then say nothing
  /// useful, so the second visit is reported as the document's mistake.
  void follow(_Schema target, Object? v, _Path path, _Run run) {
    final stack = run.following;
    for (var i = stack.length - 2; i >= 0; i -= 2) {
      if (!identical(stack[i], target)) continue;
      final seen = stack[i + 1];
      // A map or list is the same value only when it is the same object;
      // text and numbers have nothing inside to move into.
      if (!identical(seen, v) && (v is Map || v is List || seen != v)) continue;
      const message =
          'the schema refers back to itself without reading any more of '
          'the value (a reference cycle), so it cannot be checked';
      run.add(ContractViolationKind.specError, path, message);
      // Inside a oneOf or anyOf the line above only fails that alternative
      // and is then dropped; the mistake itself is reported once.
      final root = run.root;
      if (!identical(root, run) && root.reported.add(target)) {
        root.add(ContractViolationKind.specError, path, message);
      }
      return;
    }
    stack
      ..add(target)
      ..add(v);
    try {
      check(target, v, path, run);
    } finally {
      stack.length -= 2;
    }
  }

  /// Whether [v] matches [s], without reporting anything.
  bool passes(_Schema s, Object? v, _Path path, _Run run) {
    final probe = run.probe();
    check(s, v, path, probe);
    return probe.out.isEmpty;
  }
}

/// A `$ref`, resolved the first time it is used (so recursive schemas
/// compile).
class _Ref {
  _Ref(this.c, this.ref);

  final _Compiler c;
  final String ref;
  bool _done = false;
  _Schema? _target;

  _Schema? get target {
    if (!_done) {
      _done = true;
      final node = c.resolve(ref);
      _target = node == null ? null : c.compile(node);
    }
    return _target;
  }

  /// The last segment, the implicit discriminator value: `Dog` of
  /// `#/components/schemas/Dog`.
  String get name => ref.split('/').last;
}

class _Schema {
  _Schema._empty() : c = null;

  static final anything = _Schema._empty();
  static final nothing = _Schema._empty()..never = true;

  _Schema(_Compiler this.c, Map s) {
    final cc = c!;
    final r = s[r'$ref'];
    if (r is String) {
      ref = cc.ref(r);
      nullable = s['nullable'] == true || s['x-nullable'] == true;
      if (!cc.siblingsApply) return; // 3.0: siblings are ignored
      hasOwn = s.keys.any((k) => k != r'$ref' && _keywords.contains(k));
    } else {
      hasOwn = true;
    }

    nullable = s['nullable'] == true || s['x-nullable'] == true;
    final type = s['type'];
    if (type is String) {
      _types(type);
    } else if (type is List) {
      for (final t in type) {
        if (t is String) _types(t);
      }
    }
    if (s['enum'] is List) enumValues = s['enum'] as List;
    if (s.containsKey('const')) {
      hasConst = true;
      constValue = s['const'];
    }

    // Objects.
    final props = s['properties'];
    if (props is Map && props.isNotEmpty) {
      properties = {
        for (final e in props.entries) '${e.key}': cc.compile(e.value),
      };
    }
    final pattern = s['patternProperties'];
    if (pattern is Map && pattern.isNotEmpty) {
      patternProperties = [];
      for (final e in pattern.entries) {
        final re = cc.pattern('${e.key}');
        if (re == null) {
          badPatterns.add('${e.key}');
        } else {
          patternProperties!.add((re, cc.compile(e.value)));
        }
      }
    }
    final additional = s['additionalProperties'];
    if (additional == false) {
      additionalFalse = true;
    } else if (additional is Map) {
      this.additional = cc.compile(additional);
    }
    if (s['required'] is List) {
      required = [for (final x in s['required'] as List) '$x'];
    }
    minProperties = _int(s['minProperties']);
    maxProperties = _int(s['maxProperties']);
    final depReq = s['dependentRequired'];
    if (depReq is Map) {
      dependentRequired = {
        for (final e in depReq.entries)
          if (e.value is List) '${e.key}': [for (final x in e.value) '$x'],
      };
    }
    final depSchemas = s['dependentSchemas'];
    if (depSchemas is Map) {
      dependentSchemas = {
        for (final e in depSchemas.entries) '${e.key}': cc.compile(e.value),
      };
    }
    if (s.containsKey('propertyNames')) {
      propertyNames = cc.compile(s['propertyNames']);
    }

    // Arrays.
    final items = s['items'];
    if (items is List) {
      prefixItems = [for (final x in items) cc.compile(x)]; // tuple, draft 4
    } else if (items != null) {
      this.items = cc.compile(items);
    }
    final prefix = s['prefixItems'];
    if (prefix is List) prefixItems = [for (final x in prefix) cc.compile(x)];
    minItems = _int(s['minItems']);
    maxItems = _int(s['maxItems']);
    uniqueItems = s['uniqueItems'] == true;
    if (s.containsKey('contains')) {
      contains = cc.compile(s['contains']);
      minContains = _int(s['minContains']);
      maxContains = _int(s['maxContains']);
    }

    // Numbers: 3.0 writes exclusive bounds as booleans next to minimum and
    // maximum, 3.1 as numbers of their own. Either is read.
    minimum = _num(s['minimum']);
    maximum = _num(s['maximum']);
    final exMin = s['exclusiveMinimum'];
    final exMax = s['exclusiveMaximum'];
    if (exMin == true && minimum != null) {
      exclusiveMinimum = minimum;
      minimum = null;
    } else if (exMin is num) {
      exclusiveMinimum = exMin;
    }
    if (exMax == true && maximum != null) {
      exclusiveMaximum = maximum;
      maximum = null;
    } else if (exMax is num) {
      exclusiveMaximum = exMax;
    }
    multipleOf = _num(s['multipleOf']);
    if (multipleOf != null && multipleOf! <= 0) multipleOf = null;

    // Strings.
    minLength = _int(s['minLength']);
    maxLength = _int(s['maxLength']);
    final p = s['pattern'];
    if (p is String) {
      this.pattern = cc.pattern(p);
      if (this.pattern == null) badPatterns.add(p);
      patternSource = p;
    }
    if (s['format'] is String) format = s['format'] as String;

    // Combinations.
    List<_Schema>? list(Object? l) =>
        l is List && l.isNotEmpty ? [for (final x in l) cc.compile(x)] : null;
    allOf = list(s['allOf']);
    anyOf = list(s['anyOf']);
    oneOf = list(s['oneOf']);
    if (s.containsKey('not')) not = cc.compile(s['not']);
    if (s.containsKey('if')) {
      ifSchema = cc.compile(s['if']);
      if (s.containsKey('then')) thenSchema = cc.compile(s['then']);
      if (s.containsKey('else')) elseSchema = cc.compile(s['else']);
    }
    final d = s['discriminator'];
    if (d is Map && d['propertyName'] is String) {
      discriminator = d['propertyName'] as String;
      final mapping = d['mapping'];
      if (mapping is Map) {
        this.mapping = {
          for (final e in mapping.entries)
            '${e.key}': cc.ref(_mappingRef('${e.value}', cc.v2)),
        };
      }
      final branches = s['oneOf'] ?? s['anyOf'];
      if (branches is List) {
        branchRefs = [
          for (final b in branches)
            b is Map && b[r'$ref'] is String
                ? cc.ref(b[r'$ref'] as String)
                : null,
        ];
      }
    }
    readOnly = s['readOnly'] == true;
    writeOnly = s['writeOnly'] == true;
  }

  static String _mappingRef(String v, bool v2) {
    if (v.contains('#') || v.contains('/')) return v;
    return v2 ? '#/definitions/$v' : '#/components/schemas/$v';
  }

  static int? _int(Object? v) => v is num ? v.toInt() : null;
  static num? _num(Object? v) => v is num ? v : null;

  /// Keywords that constrain a value (so a `$ref` with one of them next to
  /// it is more than a reference, in 3.1).
  static const _keywords = {
    'type',
    'enum',
    'const',
    'properties',
    'patternProperties',
    'additionalProperties',
    'required',
    'minProperties',
    'maxProperties',
    'dependentRequired',
    'dependentSchemas',
    'propertyNames',
    'items',
    'prefixItems',
    'minItems',
    'maxItems',
    'uniqueItems',
    'contains',
    'minimum',
    'maximum',
    'exclusiveMinimum',
    'exclusiveMaximum',
    'multipleOf',
    'minLength',
    'maxLength',
    'pattern',
    'format',
    'allOf',
    'anyOf',
    'oneOf',
    'not',
    'if',
    'discriminator',
  };

  final _Compiler? c;
  bool never = false;
  _Ref? ref;

  /// Has keywords besides a `$ref` that apply.
  bool hasOwn = false;
  bool nullable = false;
  Set<String>? types;
  bool typeNull = false;
  List<Object?>? enumValues;
  bool hasConst = false;
  Object? constValue;

  Map<String, _Schema>? properties;
  List<(RegExp, _Schema)>? patternProperties;
  _Schema? additional;
  bool additionalFalse = false;
  List<String>? required;
  int? minProperties;
  int? maxProperties;
  Map<String, List<String>>? dependentRequired;
  Map<String, _Schema>? dependentSchemas;
  _Schema? propertyNames;

  _Schema? items;
  List<_Schema>? prefixItems;
  int? minItems;
  int? maxItems;
  bool uniqueItems = false;
  _Schema? contains;
  int? minContains;
  int? maxContains;

  num? minimum;
  num? maximum;
  num? exclusiveMinimum;
  num? exclusiveMaximum;
  num? multipleOf;

  int? minLength;
  int? maxLength;
  RegExp? pattern;
  String? patternSource;
  final badPatterns = <String>[];
  String? format;

  List<_Schema>? allOf;
  List<_Schema>? anyOf;
  List<_Schema>? oneOf;
  _Schema? not;
  _Schema? ifSchema;
  _Schema? thenSchema;
  _Schema? elseSchema;
  String? discriminator;
  Map<String, _Ref>? mapping;
  List<_Ref?>? branchRefs;

  bool readOnly = false;
  bool writeOnly = false;

  void _types(String t) {
    types ??= {};
    if (t == 'null') {
      typeNull = true;
    } else {
      (types ??= {}).add(t);
    }
  }

  // ---- checking ----

  void check(Object? v, _Path path, _Run run) {
    if (never) {
      run.fail(path, 'is not allowed here');
      return;
    }
    final cc = c;
    if (cc == null) return; // anything
    if (v == null && nullable) return;
    final r = ref;
    if (r != null) {
      final t = r.target;
      if (t == null) {
        if (run.reported.add(r)) {
          run.add(
            ContractViolationKind.specError,
            path,
            'the schema reference ${r.ref} could not be resolved',
          );
        }
      } else {
        cc.follow(t, v, path, run);
      }
      if (!hasOwn) return;
    }
    if (badPatterns.isNotEmpty && run.reported.add(this)) {
      for (final p in badPatterns) {
        run.add(
          ContractViolationKind.specError,
          path,
          'the pattern $p in the document is not a valid regular expression',
        );
      }
    }

    final ts = types;
    if (ts != null && !(v == null ? typeNull : _typeOk(v, ts))) {
      run.fail(
        path,
        'expected ${_expected(ts, typeNull)}, got ${_typeName(v)}',
      );
      return;
    }
    final e = enumValues;
    if (e != null && !e.any((x) => _equal(x, v))) {
      run.fail(
        path,
        'expected one of ${e.take(10).map(_preview).join(', ')}'
        '${e.length > 10 ? ', …' : ''}; got ${_preview(v)}',
      );
    }
    if (hasConst && !_equal(constValue, v)) {
      run.fail(path, 'expected ${_preview(constValue)}, got ${_preview(v)}');
    }

    switch (v) {
      case Map():
        _object(cc, v, path, run);
      case List():
        _array(cc, v, path, run);
      case String():
        _string(v, path, run);
      case num():
        _number(v, path, run);
    }

    final all = allOf;
    if (all != null) {
      for (final s in all) {
        cc.check(s, v, path, run);
      }
    }
    if (discriminator != null && v is Map && (oneOf != null || anyOf != null)) {
      _dispatch(cc, v, path, run);
    } else {
      if (anyOf != null) _anyOf(cc, anyOf!, v, path, run);
      if (oneOf != null) _oneOf(cc, oneOf!, v, path, run);
    }
    final n = not;
    if (n != null && cc.passes(n, v, path, run)) {
      run.fail(path, 'must not match the "not" schema');
    }
    final i = ifSchema;
    if (i != null) {
      final branch = cc.passes(i, v, path, run) ? thenSchema : elseSchema;
      if (branch != null) cc.check(branch, v, path, run);
    }
  }

  void _object(_Compiler cc, Map m, _Path path, _Run run) {
    final req = required;
    if (req != null) {
      for (final name in req) {
        if (m.containsKey(name)) continue;
        final prop = properties?[name];
        final p = prop == null ? null : cc.resolved(prop);
        if (p != null && (run.response ? p.writeOnly : p.readOnly)) continue;
        run.fail(path.prop(name), 'required property is missing');
      }
    }
    if (minProperties != null && m.length < minProperties!) {
      run.fail(
        path,
        'must have at least $minProperties ${_plural(minProperties!, 'property', 'properties')}, got ${m.length}',
      );
    }
    if (maxProperties != null && m.length > maxProperties!) {
      run.fail(
        path,
        'must have at most $maxProperties ${_plural(maxProperties!, 'property', 'properties')}, got ${m.length}',
      );
    }
    final props = properties;
    final patterns = patternProperties;
    final checksExtra = additionalFalse || additional != null;
    if (props != null || patterns != null || checksExtra) {
      for (final e in m.entries) {
        if (run.full) return;
        final key = '${e.key}';
        var known = false;
        final ps = props?[key];
        if (ps != null) {
          known = true;
          cc.check(ps, e.value, path.prop(key), run);
        }
        if (patterns != null) {
          for (final (re, s) in patterns) {
            if (re.hasMatch(key)) {
              known = true;
              cc.check(s, e.value, path.prop(key), run);
            }
          }
        }
        if (!known && checksExtra) {
          if (additionalFalse) {
            run.fail(path.prop(key), 'property is not allowed');
          } else {
            cc.check(additional!, e.value, path.prop(key), run);
          }
        }
      }
    }
    final names = propertyNames;
    if (names != null) {
      for (final k in m.keys) {
        cc.check(names, '$k', path.prop('$k'), run);
      }
    }
    final dr = dependentRequired;
    if (dr != null) {
      for (final e in dr.entries) {
        if (!m.containsKey(e.key)) continue;
        for (final r in e.value) {
          if (!m.containsKey(r)) {
            run.fail(path.prop(r), 'required when "${e.key}" is present');
          }
        }
      }
    }
    final ds = dependentSchemas;
    if (ds != null) {
      for (final e in ds.entries) {
        if (m.containsKey(e.key)) cc.check(e.value, m, path, run);
      }
    }
  }

  void _array(_Compiler cc, List l, _Path path, _Run run) {
    if (minItems != null && l.length < minItems!) {
      run.fail(
        path,
        'must have at least $minItems ${_plural(minItems!, 'item', 'items')}, got ${l.length}',
      );
    }
    if (maxItems != null && l.length > maxItems!) {
      run.fail(
        path,
        'must have at most $maxItems ${_plural(maxItems!, 'item', 'items')}, got ${l.length}',
      );
    }
    var start = 0;
    final prefix = prefixItems;
    if (prefix != null) {
      for (var i = 0; i < prefix.length && i < l.length; i++) {
        cc.check(prefix[i], l[i], path.at(i), run);
      }
      start = prefix.length;
    }
    final it = items;
    if (it != null) {
      for (var i = start; i < l.length; i++) {
        if (run.full) {
          run.truncated = true;
          return;
        }
        cc.check(it, l[i], path.at(i), run);
      }
    }
    if (uniqueItems && l.length > 1) {
      final seen = <String, int>{};
      for (var i = 0; i < l.length; i++) {
        final first = seen.putIfAbsent(_canonical(l[i]), () => i);
        if (first != i) {
          run.fail(path, 'items must be unique; items $first and $i are equal');
          break;
        }
      }
    }
    final ct = contains;
    if (ct != null) {
      var n = 0;
      for (var i = 0; i < l.length; i++) {
        if (cc.passes(ct, l[i], path.at(i), run)) n++;
      }
      final min = minContains ?? 1;
      if (n < min) {
        run.fail(
          path,
          'must contain at least $min ${_plural(min, 'item', 'items')} matching "contains", got $n',
        );
      }
      if (maxContains != null && n > maxContains!) {
        run.fail(
          path,
          'must contain at most $maxContains ${_plural(maxContains!, 'item', 'items')} matching "contains", got $n',
        );
      }
    }
  }

  void _string(String s, _Path path, _Run run) {
    if (minLength != null || maxLength != null) {
      final n = s.runes.length;
      if (minLength != null && n < minLength!) {
        run.fail(
          path,
          'must be at least $minLength ${_plural(minLength!, 'character', 'characters')} long, got $n',
        );
      }
      if (maxLength != null && n > maxLength!) {
        run.fail(
          path,
          'must be at most $maxLength ${_plural(maxLength!, 'character', 'characters')} long, got $n',
        );
      }
    }
    final p = pattern;
    if (p != null && !p.hasMatch(s)) {
      run.fail(path, 'does not match the pattern $patternSource');
    }
    final f = format;
    if (f != null && !_formatOk(f, s)) {
      run.fail(path, '${_preview(s)} is not a valid $f');
    }
  }

  void _number(num v, _Path path, _Run run) {
    if (minimum != null && v < minimum!) {
      run.fail(path, 'must be at least $minimum, got $v');
    }
    if (maximum != null && v > maximum!) {
      run.fail(path, 'must be at most $maximum, got $v');
    }
    if (exclusiveMinimum != null && v <= exclusiveMinimum!) {
      run.fail(path, 'must be greater than $exclusiveMinimum, got $v');
    }
    if (exclusiveMaximum != null && v >= exclusiveMaximum!) {
      run.fail(path, 'must be less than $exclusiveMaximum, got $v');
    }
    final m = multipleOf;
    if (m != null) {
      final q = v / m;
      if ((q - q.roundToDouble()).abs() > 1e-9 * (q.abs() + 1)) {
        run.fail(path, 'must be a multiple of $m, got $v');
      }
    }
    if (format == 'int32' && v is int && (v < -2147483648 || v > 2147483647)) {
      run.fail(path, '$v does not fit in an int32');
    }
  }

  void _anyOf(
    _Compiler cc,
    List<_Schema> list,
    Object? v,
    _Path path,
    _Run run,
  ) {
    for (final s in list) {
      if (cc.passes(s, v, path, run)) return;
    }
    _closest(cc, list, 'anyOf', v, path, run);
  }

  void _oneOf(
    _Compiler cc,
    List<_Schema> list,
    Object? v,
    _Path path,
    _Run run,
  ) {
    var n = 0;
    for (final s in list) {
      if (cc.passes(s, v, path, run) && ++n > 1) break;
    }
    if (n == 1) return;
    if (n > 1) {
      run.fail(
        path,
        'matches more than one of the ${list.length} oneOf alternatives, '
        'expected exactly one',
      );
      return;
    }
    _closest(cc, list, 'oneOf', v, path, run);
  }

  /// No alternative matched: report the closest one's problems when its
  /// type matched (they are inside the value), else one line.
  void _closest(
    _Compiler cc,
    List<_Schema> list,
    String keyword,
    Object? v,
    _Path path,
    _Run run,
  ) {
    // Asked only whether the value matches, there is nothing to explain.
    // Explaining checks every alternative a second time, and doing that at
    // each level of a nested oneOf or anyOf doubled the work per level: a
    // value twenty levels deep with a mistake at the bottom took a million
    // times as long as it should.
    if (run.verdictOnly) {
      run.fail(
        path,
        'does not match any of the ${list.length} $keyword alternatives',
      );
      return;
    }
    final here = '$path';
    List<ContractViolation>? best;
    for (final s in list) {
      final probe = run.probe(20);
      cc.check(s, v, path, probe);
      final inside = probe.out.every(
        (x) => x.path.length > here.length && x.path.startsWith(here),
      );
      if (!inside) continue;
      if (best == null || probe.out.length < best.length) best = probe.out;
    }
    if (best != null && best.isNotEmpty) {
      for (final x in best) {
        run.add(x.kind, _Path(x.path), x.message);
      }
      return;
    }
    run.fail(
      path,
      'does not match any of the ${list.length} $keyword alternatives',
    );
  }

  void _dispatch(_Compiler cc, Map m, _Path path, _Run run) {
    final prop = discriminator!;
    final value = m[prop];
    if (value is! String) {
      run.fail(
        path.prop(prop),
        value == null
            ? 'the discriminator property is missing'
            : 'the discriminator must be a string, got ${_typeName(value)}',
      );
      return;
    }
    _Schema? target;
    final mapped = mapping?[value];
    if (mapped != null) {
      target = mapped.target;
      if (target == null) {
        if (run.reported.add(mapped)) {
          run.add(
            ContractViolationKind.specError,
            path,
            'the discriminator mapping ${mapped.ref} could not be resolved',
          );
        }
        return;
      }
    } else {
      final refs = branchRefs ?? const [];
      final list = oneOf ?? anyOf!;
      for (var i = 0; i < refs.length && i < list.length; i++) {
        if (refs[i]?.name == value) {
          target = list[i];
          break;
        }
      }
    }
    if (target == null) {
      final known = {
        ...?mapping?.keys,
        for (final r in branchRefs ?? const <_Ref?>[]) ?r?.name,
      };
      run.fail(
        path.prop(prop),
        '${_preview(value)} is not a known value'
        '${known.isEmpty ? '' : ' (${known.join(', ')})'}',
      );
      return;
    }
    // A mapping names its target by reference too.
    cc.follow(target, m, path, run);
  }
}

// ---- helpers --------------------------------------------------------------------

/// Whether non-null [v] has one of the JSON Schema types [ts]. A whole
/// double such as 2.0 is an integer, as in JSON Schema.
bool _typeOk(Object v, Set<String> ts) => switch (v) {
  bool() => ts.contains('boolean'),
  int() => ts.contains('integer') || ts.contains('number'),
  double() =>
    ts.contains('number') ||
        (ts.contains('integer') && v.isFinite && v == v.truncateToDouble()),
  String() => ts.contains('string'),
  List() => ts.contains('array'),
  Map() => ts.contains('object'),
  _ => true,
};

String _expected(Set<String> ts, bool orNull) =>
    [...ts, if (orNull) 'null'].join(' or ');

String _typeName(Object? v) => switch (v) {
  null => 'null',
  bool() => 'boolean',
  int() => 'integer',
  num() => 'number',
  String() => 'string',
  List() => 'array',
  Map() => 'object',
  _ => v.runtimeType.toString(),
};

String _plural(int n, String one, String many) => n == 1 ? one : many;

String _preview(Object? v) {
  String text;
  try {
    text = jsonEncode(v);
  } catch (_) {
    text = '$v';
  }
  return text.length <= 40 ? text : '${text.substring(0, 37)}...';
}

/// JSON equality: numbers by value, maps regardless of key order.
bool _equal(Object? a, Object? b) {
  if (a is num && b is num) return a == b;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_equal(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (!b.containsKey(e.key) || !_equal(e.value, b[e.key])) return false;
    }
    return true;
  }
  return a == b;
}

/// A text form that is equal for [_equal] values.
String _canonical(Object? v) => switch (v) {
  Map() =>
    '{${(v.keys.map((k) => '$k').toList()..sort()).map((k) => '${jsonEncode(k)}:${_canonical(v[k])}').join(',')}}',
  List() => '[${v.map(_canonical).join(',')}]',
  num() => v == v.truncateToDouble() && v.isFinite ? '${v.toInt()}' : '$v',
  _ => jsonEncode(v),
};

final _dateRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final _timeRe = RegExp(
  r'^(\d{2}):(\d{2}):(\d{2})(\.\d+)?([Zz]|[+-](\d{2}):(\d{2}))$',
);
final _uuidRe = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final _emailRe = RegExp(r'^[^\s@]+@[^\s@.]+(\.[^\s@.]+)*$');
final _hostLabel = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$');
final _ipv4Re = RegExp(
  r'^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$',
);
final _base64Re = RegExp(r'^[A-Za-z0-9+/]*={0,2}$');

bool _validDate(String s) {
  final m = _dateRe.firstMatch(s);
  if (m == null) return false;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (mo < 1 || mo > 12 || d < 1) return false;
  final days = DateTime.utc(y, mo + 1, 0).day;
  return d <= days;
}

bool _validTime(String s) {
  final m = _timeRe.firstMatch(s);
  if (m == null) return false;
  final h = int.parse(m.group(1)!);
  final mi = int.parse(m.group(2)!);
  final se = int.parse(m.group(3)!);
  if (h > 23 || mi > 59 || se > 60) return false;
  if (m.group(6) != null) {
    if (int.parse(m.group(6)!) > 23 || int.parse(m.group(7)!) > 59) {
      return false;
    }
  }
  return true;
}

bool _formatOk(String format, String s) {
  switch (format) {
    case 'date-time':
      final t = s.indexOf(RegExp('[Tt ]'));
      return t == 10 &&
          _validDate(s.substring(0, 10)) &&
          _validTime(s.substring(11));
    case 'date':
      return _validDate(s);
    case 'time':
      return _validTime(s);
    case 'email' || 'idn-email':
      return _emailRe.hasMatch(s);
    case 'uuid':
      return _uuidRe.hasMatch(s);
    case 'uri' || 'iri':
      if (s.contains(RegExp(r'\s'))) return false;
      final u = Uri.tryParse(s);
      return u != null && u.hasScheme;
    case 'uri-reference' || 'iri-reference':
      return !s.contains(RegExp(r'\s')) && Uri.tryParse(s) != null;
    case 'hostname' || 'idn-hostname':
      if (s.isEmpty || s.length > 253) return false;
      final host = s.endsWith('.') ? s.substring(0, s.length - 1) : s;
      return host.split('.').every(_hostLabel.hasMatch);
    case 'ipv4':
      return _ipv4Re.hasMatch(s);
    case 'ipv6':
      if (!s.contains(':')) return false;
      try {
        Uri.parseIPv6Address(s);
        return true;
      } on FormatException {
        return false;
      }
    case 'byte':
      return s.length % 4 == 0 && _base64Re.hasMatch(s);
  }
  return true;
}
