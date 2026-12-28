import 'dart:convert';

import '../models/models.dart';
import 'contract_check.dart';
import 'openapi_contract.dart' show notDecoded;
import 'redact.dart';

const _missing = Object();

/// Walks a dot/bracket path like `data.items[0].name` into decoded JSON.
/// Returns [_missing] (checked via [jsonPathFound]) when the path breaks.
Object? jsonAtPath(Object? root, String path) {
  Object? cur = root;
  final re = RegExp(r'([^.\[\]]+)|\[(\d+)\]');
  for (final m in re.allMatches(path)) {
    final key = m.group(1);
    if (key != null) {
      if (cur is Map && cur.containsKey(key)) {
        cur = cur[key];
      } else {
        return _missing;
      }
    } else {
      final i = int.parse(m.group(2)!);
      if (cur is List && i >= 0 && i < cur.length) {
        cur = cur[i];
      } else {
        return _missing;
      }
    }
  }
  return cur;
}

bool jsonPathFound(Object? v) => !identical(v, _missing);

/// What checks need besides the response: the request as sent, for the
/// OpenAPI check, and that check's document.
class CheckContext {
  const CheckContext({
    this.method = 'GET',
    this.url = '',
    this.spec,
    this.checkEveryResponse = false,
  });

  /// The method and URL as sent (variables resolved), which pick the
  /// operation in the spec.
  final String method;
  final String url;

  /// The document "Matches the OpenAPI spec" uses; null when nobody looked
  /// one up (the check is skipped).
  final ContractSpec? spec;

  /// Check the response against [spec] even when the request has no such
  /// check of its own (the runner's "Check every response against the
  /// spec", the CLI's `--contract`).
  final bool checkEveryResponse;
}

/// "Body matches pattern" reads at most this much of the body.
const bodyPatternLimit = 1024 * 1024;

/// Evaluates every enabled assertion of [request] against [res].
List<AssertionResult> evaluateAssertions(
  RequestModel request,
  ResponseData res, {
  CheckContext context = const CheckContext(),
}) {
  final body = _Body(res);
  final out = <AssertionResult>[];
  var contractChecked = false;
  for (final a in request.assertions.where((a) => a.enabled)) {
    out.add(_one(a, res, body, context));
    if (a.kind == AssertKind.matchesSpec) contractChecked = true;
  }
  if (context.checkEveryResponse && !contractChecked) {
    out.add(
      _one(AssertionModel(kind: AssertKind.matchesSpec), res, body, context),
    );
  }
  return out;
}

/// Whether [request] has an enabled "Matches the OpenAPI spec" check, so
/// its spec must be looked up before it is sent.
bool wantsContract(RequestModel request) => request.assertions.any(
  (a) => a.enabled && a.kind == AssertKind.matchesSpec,
);

/// A short name for [a], as reports list it: the kind, its target, and
/// what it expects when that is short (never a schema).
String checkName(AssertionModel a) {
  final k = a.kind;
  final base = k.hasTarget && a.target.trim().isNotEmpty
      ? '${k.label} ${a.target.trim()}'
      : k.label;
  if (!k.hasExpected || a.expected.isEmpty || k == AssertKind.jsonSchema) {
    return base;
  }
  final want = a.expected.replaceAll(RegExp(r'\s+'), ' ');
  return '$base ${want.length <= 80 ? want : '${want.substring(0, 77)}...'}';
}

/// The response body, decoded once for all the checks that read it.
class _Body {
  _Body(this.res);

  final ResponseData res;
  late final String text = res.bodyText;

  /// The first [bodyPatternLimit] bytes as text, and whether that is all.
  late final (String, bool) head = res.bodyBytes.length <= bodyPatternLimit
      ? (text, false)
      : (
          utf8.decode(
            res.bodyBytes.sublist(0, bodyPatternLimit),
            allowMalformed: true,
          ),
          true,
        );

  bool decoded = false;
  bool valid = false;
  Object? value;

  /// Whether the body is JSON; [json] is its value then.
  bool get isJson {
    if (!decoded) {
      decoded = true;
      try {
        value = jsonDecode(text);
        valid = true;
      } catch (_) {
        valid = false;
      }
    }
    return valid;
  }

  Object? get json => isJson ? value : null;
}

AssertionResult _one(
  AssertionModel a,
  ResponseData res,
  _Body body,
  CheckContext ctx,
) {
  if (res.error != null) {
    return AssertionResult(a, false, 'request failed: ${res.error}');
  }
  switch (a.kind) {
    case AssertKind.statusEquals:
      // A class such as "2xx" matches any status in that hundred.
      final cls = RegExp(
        r'^([1-5])xx$',
        caseSensitive: false,
      ).firstMatch(a.expected.trim());
      if (cls != null) {
        final ok = res.statusCode ~/ 100 == int.parse(cls.group(1)!);
        return AssertionResult(
          a,
          ok,
          'expected ${a.expected.trim()}, got ${res.statusCode}',
        );
      }
      final want = int.tryParse(a.expected.trim());
      if (want == null) {
        return AssertionResult(a, false, '"${a.expected}" is not a number');
      }
      return AssertionResult(
        a,
        res.statusCode == want,
        'expected $want, got ${res.statusCode}',
      );
    case AssertKind.bodyContains:
      final ok = body.text.contains(a.expected);
      return AssertionResult(
        a,
        ok,
        ok ? 'found "${_trunc(a.expected)}"' : 'not found in body',
      );
    case AssertKind.jsonEquals:
      if (!body.isJson) {
        return AssertionResult(a, false, 'body is not valid JSON');
      }
      final v = jsonAtPath(body.json, a.target.trim());
      if (!jsonPathFound(v)) {
        return AssertionResult(a, false, 'path "${a.target}" not found');
      }
      // An object or array is compared with the JSON that was typed,
      // whatever its spacing and key order; its text form ({a: 1}) would
      // never equal any JSON. Other values compare as text, as before.
      final structured = v is Map || v is List;
      final actual = structured ? jsonEncode(v) : (v?.toString() ?? 'null');
      return AssertionResult(
        a,
        structured ? _sameJson(v, a.expected) : actual == a.expected,
        'expected "${_trunc(a.expected)}", got "${_trunc(actual)}"',
      );
    case AssertKind.headerContains:
      final name = a.target.trim();
      final value = _header(res, name);
      if (value == null) {
        return AssertionResult(a, false, 'header "${a.target}" is absent');
      }
      if (a.expected.isEmpty) {
        return AssertionResult(a, true, 'header present');
      }
      final ok = value.toLowerCase().contains(a.expected.toLowerCase());
      final shown = _trunc(Redactor.standard.headerValue(name, value));
      return AssertionResult(
        a,
        ok,
        ok ? 'matched "$shown"' : 'value is "$shown"',
      );
    case AssertKind.timeBelow:
      final limit = int.tryParse(a.expected.trim());
      if (limit == null) {
        return AssertionResult(a, false, '"${a.expected}" is not a number');
      }
      return AssertionResult(
        a,
        res.durationMs < limit,
        'took ${res.durationMs} ms (limit $limit ms)',
      );
    case AssertKind.bodyMatches:
      final re = _Pattern.of(a.expected);
      if (re.error != null) return AssertionResult(a, false, re.error!);
      final (text, cut) = body.head;
      final m = re.regExp!.firstMatch(text);
      if (m == null) {
        return AssertionResult(
          a,
          false,
          cut
              ? 'no match in the first 1 MB of the body'
              : 'no match in the body',
        );
      }
      return AssertionResult(
        a,
        true,
        'matched "${_trunc(Redactor.standard.text(m.group(0)!))}"',
      );
    case AssertKind.jsonExists:
    case AssertKind.jsonNotExists:
      if (!body.isJson) {
        return AssertionResult(a, false, 'body is not valid JSON');
      }
      final path = a.target.trim();
      final v = jsonAtPath(body.json, path);
      final found = jsonPathFound(v);
      final where = path.isEmpty ? 'the body' : '"$path"';
      if (a.kind == AssertKind.jsonExists) {
        return found
            ? AssertionResult(
                a,
                true,
                'found ${_article(_typeOf(v))} at $where',
              )
            : AssertionResult(a, false, 'path "$path" not found');
      }
      return found
          ? AssertionResult(a, false, 'found ${_article(_typeOf(v))} at $where')
          : AssertionResult(a, true, 'path "$path" is absent');
    case AssertKind.jsonType:
      final wanted = [
        for (final t in a.expected.split(RegExp(r'[,|]')))
          if (t.trim().isNotEmpty) t.trim().toLowerCase(),
      ];
      if (wanted.isEmpty) {
        return AssertionResult(a, false, 'choose a type to expect');
      }
      for (final t in wanted) {
        if (!jsonTypeNames.contains(t)) {
          return AssertionResult(
            a,
            false,
            'unknown type "$t"; use ${_or(jsonTypeNames)}',
          );
        }
      }
      if (!body.isJson) {
        return AssertionResult(a, false, 'body is not valid JSON');
      }
      final v = jsonAtPath(body.json, a.target.trim());
      if (!jsonPathFound(v)) {
        return AssertionResult(a, false, 'path "${a.target}" not found');
      }
      final ok = wanted.any((t) => _isType(v, t));
      final actual = _typeOf(v);
      return AssertionResult(
        a,
        ok,
        ok ? 'is $actual' : 'expected ${_or(wanted)}, got $actual',
      );
    case AssertKind.arrayLengthEquals:
    case AssertKind.arrayLengthAtLeast:
    case AssertKind.arrayLengthAtMost:
      final n = int.tryParse(a.expected.trim());
      if (n == null || n < 0) {
        return AssertionResult(
          a,
          false,
          '"${a.expected}" is not a whole number',
        );
      }
      if (!body.isJson) {
        return AssertionResult(a, false, 'body is not valid JSON');
      }
      final path = a.target.trim();
      final v = jsonAtPath(body.json, path);
      if (!jsonPathFound(v)) {
        return AssertionResult(a, false, 'path "$path" not found');
      }
      if (v is! List) {
        return AssertionResult(
          a,
          false,
          'expected an array at ${path.isEmpty ? 'the body' : '"$path"'}, '
          'got ${_article(_typeOf(v))}',
        );
      }
      final (ok, want) = switch (a.kind) {
        AssertKind.arrayLengthAtLeast => (v.length >= n, 'at least $n'),
        AssertKind.arrayLengthAtMost => (v.length <= n, 'at most $n'),
        _ => (v.length == n, '$n'),
      };
      return AssertionResult(a, ok, 'length is ${v.length} (expected $want)');
    case AssertKind.headerExists:
      final name = a.target.trim();
      if (name.isEmpty) {
        return AssertionResult(a, false, 'enter a header name');
      }
      return _header(res, name) == null
          ? AssertionResult(a, false, 'header "$name" is absent')
          : AssertionResult(a, true, 'header present');
    case AssertKind.headerMatches:
      final name = a.target.trim();
      if (name.isEmpty) {
        return AssertionResult(a, false, 'enter a header name');
      }
      final re = _Pattern.of(a.expected);
      if (re.error != null) return AssertionResult(a, false, re.error!);
      final value = _header(res, name);
      if (value == null) {
        return AssertionResult(a, false, 'header "$name" is absent');
      }
      final ok = re.regExp!.hasMatch(value);
      final shown = _trunc(Redactor.standard.headerValue(name, value));
      return AssertionResult(
        a,
        ok,
        ok ? 'matched "$shown"' : 'value is "$shown"',
      );
    case AssertKind.jsonSchema:
      final schema = InlineSchema.parse(a.expected);
      if (schema.error != null) {
        return AssertionResult(
          a,
          false,
          'the schema is not valid: ${schema.error}',
        );
      }
      if (!body.isJson) {
        return AssertionResult(a, false, 'body is not valid JSON');
      }
      final path = a.target.trim();
      final v = jsonAtPath(body.json, path);
      if (!jsonPathFound(v)) {
        return AssertionResult(a, false, 'path "$path" not found');
      }
      final found = schema.contract!.validateValue(
        v,
        schema.schema,
        path: path.isEmpty ? 'body' : path,
        maxViolations: maxViolations,
      );
      if (found.isEmpty) return AssertionResult(a, true, 'matches the schema');
      final capped = found.length >= maxViolations;
      return _problems(a, '${_count(found.length, capped)} with the schema', [
        for (final v in found) '$v',
      ], capped: capped);
    case AssertKind.matchesSpec:
      return _contract(a, res, body, ctx);
  }
}

AssertionResult _contract(
  AssertionModel a,
  ResponseData res,
  _Body body,
  CheckContext ctx,
) {
  final spec = ctx.spec;
  final contract = spec?.contract;
  if (contract == null) {
    return AssertionResult.skipped(
      a,
      spec?.reason ?? 'There is no OpenAPI spec to check against.',
    );
  }
  final url = ctx.url.isNotEmpty ? ctx.url : (res.finalUrl ?? '');
  final headers = {
    for (final e in res.headers.entries) e.key: e.value.join(', '),
  };
  final type = res.contentType?.toLowerCase() ?? '';
  // A JSON body another check decoded is not decoded again.
  final reuse = type.contains('json') && body.decoded && body.valid;
  final r = contract.validateResponse(
    method: ctx.method,
    url: url,
    status: res.statusCode,
    headers: headers,
    body: reuse ? null : body.text,
    decodedBody: reuse ? body.value : notDecoded,
    maxViolations: maxViolations,
  );
  if (r.ok) {
    final what = [?r.response, ?r.mediaType].join(', ');
    return AssertionResult(a, true, 'matches ${r.operation} ($what)');
  }
  if (!r.matched) {
    final why = r.violations.isEmpty
        ? 'no operation in the spec matches this request'
        : r.violations.first.message;
    return AssertionResult(a, false, Redactor.standard.text(why));
  }
  return _problems(
    a,
    '${_count(r.violations.length, r.truncated)} with ${r.operation}',
    [for (final v in r.violations) '$v'],
    capped: r.truncated,
  );
}

/// A failed schema or contract check: [summary], the first problems, and
/// how many more there are; a single problem is the message itself.
/// Credentials in them are masked.
AssertionResult _problems(
  AssertionModel a,
  String summary,
  List<String> all, {
  required bool capped,
}) {
  if (all.length == 1 && !capped) {
    return AssertionResult(
      a,
      false,
      _trunc(Redactor.standard.text(all.single), 300),
    );
  }
  final shown = all.take(shownViolations).toList();
  return AssertionResult(
    a,
    false,
    summary,
    details: [for (final s in shown) _trunc(Redactor.standard.text(s), 300)],
    moreDetails: all.length - shown.length,
    moreAtLeast: capped,
  );
}

String _count(int n, bool capped) =>
    '${capped ? 'at least ' : ''}$n problem${n == 1 ? '' : 's'}';

/// The header's values joined, or null when it is not there.
String? _header(ResponseData res, String name) {
  final lower = name.toLowerCase();
  String? value;
  for (final e in res.headers.entries) {
    if (e.key.toLowerCase() == lower) value = e.value.join(', ');
  }
  return value;
}

String _typeOf(Object? v) => switch (v) {
  null => 'null',
  bool() => 'boolean',
  int() => 'integer',
  final double d =>
    d.isFinite && d == d.truncateToDouble() ? 'integer' : 'number',
  String() => 'string',
  List() => 'array',
  Map() => 'object',
  _ => 'unknown',
};

bool _isType(Object? v, String t) => switch (t) {
  'number' => v is num,
  _ => _typeOf(v) == t,
};

String _article(String type) =>
    type == 'null' ? 'null' : '${'aeiou'.contains(type[0]) ? 'an' : 'a'} $type';

String _or(List<String> words) => words.length <= 1
    ? words.join()
    : '${words.sublist(0, words.length - 1).join(', ')} or ${words.last}';

String _trunc(String s, [int max = 60]) =>
    s.length <= max ? s : '${s.substring(0, max - 1)}…';

/// Whether the object or array [value] is the JSON written in [expected].
bool _sameJson(Object? value, String expected) {
  try {
    return _deepEquals(value, jsonDecode(expected));
  } on FormatException {
    return false;
  }
}

bool _deepEquals(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && _deepEquals(a[k], b[k]));
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// A pattern typed into a check: plain (`^ok$`) or with flags
/// (`/^ok$/i`), compiled once.
class _Pattern {
  _Pattern._(this.regExp, this.error);

  final RegExp? regExp;
  final String? error;

  static final _cache = <String, _Pattern>{};
  static final _withFlags = RegExp(r'^/(.*)/([imsu]*)$', dotAll: true);

  static _Pattern of(String source) {
    final hit = _cache[source];
    if (hit != null) return hit;
    if (_cache.length >= 64) _cache.remove(_cache.keys.first);
    return _cache[source] = _compile(source);
  }

  static _Pattern _compile(String source) {
    if (source.isEmpty) return _Pattern._(null, 'the pattern is empty');
    var pattern = source;
    var flags = '';
    final m = _withFlags.firstMatch(source);
    if (m != null && m.group(1)!.isNotEmpty) {
      pattern = m.group(1)!;
      flags = m.group(2)!;
    }
    try {
      return _Pattern._(
        RegExp(
          pattern,
          caseSensitive: !flags.contains('i'),
          multiLine: flags.contains('m'),
          dotAll: flags.contains('s'),
          unicode: flags.contains('u'),
        ),
        null,
      );
    } on FormatException catch (e) {
      final why = e.message.split('\n').first.trim();
      return _Pattern._(
        null,
        'invalid pattern: ${why.isEmpty ? 'it does not compile' : why}',
      );
    }
  }
}
