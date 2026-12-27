/// The routes a mock server answers, built from a collection's saved
/// response examples. Pure Dart: the app and `apiworkbench-cli mock` share
/// it.
///
/// A request with examples becomes a route: its method and the path of its
/// URL, where `:name` segments and unresolved `{{variables}}` match any one
/// segment. A leading `{{baseUrl}}`-style variable is the server address
/// and is dropped, so pointing that variable at the mock is all a client
/// needs.
///
/// Built to stay small: a route holds its segments and a reference to each
/// example's body string (never a copy), and a body is encoded to bytes only
/// when it is first served.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../../models/models.dart';
import '../request_builder.dart' show substituteVars;

/// One saved example a route can answer with.
class MockReply {
  MockReply._({
    required this.id,
    required this.name,
    required this.status,
    required this.reason,
    required this.headers,
    required this.body,
    required this.query,
    required this.templated,
    required this.usesBody,
  });

  final String id;
  final String name;
  final int status;
  final String reason;

  /// Header names and values in pairs: `[name0, value0, name1, value1…]`.
  /// Headers that describe the original transfer (length, encoding,
  /// connection) are left out; the server writes its own.
  final List<String> headers;

  /// The example's body: the same string the collection holds.
  final String body;

  /// Query parameters of the request the example was saved from, used to
  /// tell examples of one route apart.
  final Map<String, String> query;

  /// The body or a header value holds `{{…}}` and is filled in per request.
  final bool templated;

  /// A placeholder reads the incoming request body (`{{$body…}}`).
  final bool usesBody;

  Uint8List? _bytes;

  /// Whether the encoded body is being kept.
  bool get cached => _bytes != null;

  String? get contentType {
    for (var i = 0; i < headers.length; i += 2) {
      if (headers[i].toLowerCase() == 'content-type') return headers[i + 1];
    }
    return null;
  }
}

/// A method and path pattern with the examples that answer it.
class MockRoute {
  MockRoute._(this.method, this.segments, this.names, this.requestName);

  /// Upper-case HTTP method.
  final String method;

  /// Decoded path segments; null where any one segment matches.
  final List<String?> segments;

  /// The parameter name for each null in [segments] (null elsewhere).
  final List<String?> names;

  /// Name of the (first) request this route came from.
  final String requestName;

  final List<MockReply> replies = [];

  int get paramCount {
    var n = 0;
    for (final s in segments) {
      if (s == null) n++;
    }
    return n;
  }

  /// The path as shown to people: `/users/:id/orders`.
  late final String pattern = segments.isEmpty
      ? '/'
      : [
          for (var i = 0; i < segments.length; i++)
            '/${segments[i] ?? ':${names[i]}'}',
        ].join();

  /// The first 2xx example, else the first.
  MockReply get defaultReply {
    for (final r in replies) {
      if (r.status >= 200 && r.status < 300) return r;
    }
    return replies.first;
  }
}

/// A request the table leaves out, and why.
class MockSkipped {
  const MockSkipped(this.requestName, this.reason);
  final String requestName;
  final String reason;
}

/// What [MockTable.match] found.
class MockMatch {
  const MockMatch(this.route, this.pathSegments);
  final MockRoute route;

  /// The request's decoded path segments (parameter values by position).
  final List<String> pathSegments;

  /// Value of the path parameter [name], or null.
  String? param(String name) {
    final names = route.names;
    for (var i = 0; i < names.length; i++) {
      if (names[i] == name) return pathSegments[i];
    }
    return null;
  }
}

/// Every route of one collection.
class MockTable {
  MockTable._(this.collectionName, this.vars);

  /// A table with no routes.
  factory MockTable.empty([String name = '']) => MockTable._(name, const {});

  final String collectionName;

  /// The variables placeholders in bodies and headers resolve against.
  final Map<String, String> vars;

  /// Routes in collection order.
  final List<MockRoute> routes = [];

  /// Requests that got no route.
  final List<MockSkipped> skipped = [];

  // Fully literal routes by 'METHOD /a/b'.
  final Map<String, MockRoute> _literal = {};

  // Routes with parameters by segment count, most specific first.
  final Map<int, List<MockRoute>> _patterns = {};

  // Bytes of encoded bodies currently kept.
  int _cachedBytes = 0;

  /// How many encoded body bytes may be kept in total. Bodies beyond it are
  /// encoded on each request, which costs time, not memory.
  static const cacheBudget = 1024 * 1024;

  /// Bytes of encoded bodies currently kept (at most [cacheBudget]).
  int get cachedBytes => _cachedBytes;

  int get replyCount {
    var n = 0;
    for (final r in routes) {
      n += r.replies.length;
    }
    return n;
  }

  /// Builds the table for [collection]. [vars] are the variables its URLs,
  /// headers and bodies resolve against (collection, environment, globals).
  factory MockTable.compile(
    CollectionModel collection, [
    Map<String, String> vars = const {},
  ]) {
    final t = MockTable._(collection.name, vars);
    final byKey = <String, MockRoute>{};
    for (final r in collection.requests) {
      if (r.kind != RequestKind.http) {
        t.skipped.add(
          MockSkipped(r.name, '${r.kind.name} requests are not mocked'),
        );
        continue;
      }
      if (r.examples.isEmpty) {
        t.skipped.add(MockSkipped(r.name, 'no saved example'));
        continue;
      }
      final method = r.method.trim().toUpperCase();
      final path = _pathOf(r.url, vars);
      final key =
          '$method ${[for (final s in path.segments) s ?? '\u0000'].join('/')}';
      var route = byKey[key];
      if (route == null) {
        route = MockRoute._(method, path.segments, path.names, r.name);
        byKey[key] = route;
        t.routes.add(route);
        if (route.paramCount == 0) {
          t._literal['$method /${path.segments.join('/')}'] = route;
        } else {
          (t._patterns[path.segments.length] ??= []).add(route);
        }
      }
      for (final e in r.examples) {
        route.replies.add(_reply(e));
      }
    }
    for (final list in t._patterns.values) {
      // Fewer parameters first; among equals, the one whose literal
      // segments come earlier.
      list.sort((a, b) {
        final c = a.paramCount.compareTo(b.paramCount);
        if (c != 0) return c;
        for (var i = 0; i < a.segments.length; i++) {
          final al = a.segments[i] != null, bl = b.segments[i] != null;
          if (al != bl) return al ? -1 : 1;
        }
        return 0;
      });
    }
    return t;
  }

  /// The route for [method] and the decoded [pathSegments], or null. HEAD
  /// falls back to the GET route.
  MockMatch? match(String method, List<String> pathSegments) {
    final found = _find(method, pathSegments);
    if (found != null) return MockMatch(found, pathSegments);
    if (method == 'HEAD') {
      final get = _find('GET', pathSegments);
      if (get != null) return MockMatch(get, pathSegments);
    }
    return null;
  }

  MockRoute? _find(String method, List<String> segs) {
    if (_literal.isNotEmpty) {
      final hit = _literal['$method /${segs.join('/')}'];
      if (hit != null) return hit;
    }
    final candidates = _patterns[segs.length];
    if (candidates == null) return null;
    outer:
    for (final r in candidates) {
      if (r.method != method) continue;
      final want = r.segments;
      for (var i = 0; i < want.length; i++) {
        final w = want[i];
        if (w != null && w != segs[i]) continue outer;
      }
      return r;
    }
    return null;
  }

  /// The methods that have a route for [pathSegments] (for `405` answers).
  List<String> methodsFor(List<String> pathSegments) {
    final out = <String>[];
    for (final r in routes) {
      if (r.segments.length != pathSegments.length) continue;
      var ok = true;
      for (var i = 0; i < r.segments.length; i++) {
        final w = r.segments[i];
        if (w != null && w != pathSegments[i]) {
          ok = false;
          break;
        }
      }
      if (ok && !out.contains(r.method)) out.add(r.method);
    }
    return out;
  }

  /// Picks the example of [route] to answer with.
  ///
  /// In order: the example whose id is [wantId], whose name is [wantName]
  /// (case-insensitive), the first with status [wantCode]; then the example
  /// saved from a request whose query parameters are all in [query] (the
  /// one with the most); then the first 2xx example. Returns null when
  /// [wantId] or [wantName] names no example, and when [wantCode] has none
  /// (the server then answers with that bare status).
  MockReply? pick(
    MockRoute route, {
    String? wantId,
    String? wantName,
    int? wantCode,
    Map<String, String> query = const {},
  }) {
    final replies = route.replies;
    if (wantId != null && wantId.isNotEmpty) {
      for (final r in replies) {
        if (r.id == wantId) return r;
      }
      return null;
    }
    if (wantName != null && wantName.isNotEmpty) {
      final lower = wantName.toLowerCase();
      for (final r in replies) {
        if (r.name.toLowerCase() == lower) return r;
      }
      return null;
    }
    if (wantCode != null) {
      for (final r in replies) {
        if (r.status == wantCode) return r;
      }
      return null;
    }
    if (replies.length == 1) return replies.first;
    if (query.isNotEmpty) {
      MockReply? best;
      for (final r in replies) {
        if (r.query.isEmpty) continue;
        var all = true;
        for (final e in r.query.entries) {
          if (query[e.key] != e.value) {
            all = false;
            break;
          }
        }
        if (all && (best == null || r.query.length > best.query.length)) {
          best = r;
        }
      }
      if (best != null) return best;
    }
    return route.defaultReply;
  }

  /// The bytes of [reply]'s body when it has no placeholders. Kept after the
  /// first call while the table's [cacheBudget] allows.
  Uint8List staticBody(MockReply reply) {
    final kept = reply._bytes;
    if (kept != null) return kept;
    final bytes = utf8.encode(reply.body);
    if (_cachedBytes + bytes.length <= cacheBudget) {
      reply._bytes = bytes;
      _cachedBytes += bytes.length;
    }
    return bytes;
  }

  static MockReply _reply(ResponseExample e) {
    final headers = <String>[];
    var templated = e.body.contains('{{');
    for (final h in e.headers) {
      if (!h.enabled || h.key.isEmpty) continue;
      if (_dropped.contains(h.key.toLowerCase())) continue;
      headers
        ..add(h.key)
        ..add(h.value);
      if (h.value.contains('{{')) templated = true;
    }
    final saved = e.originalRequest;
    final query = <String, String>{};
    if (saved != null) {
      for (final p in saved.params) {
        if (p.enabled && p.key.isNotEmpty) query[p.key] = p.value;
      }
      final q = saved.url.indexOf('?');
      if (q >= 0) {
        final hash = saved.url.indexOf('#', q);
        final text = saved.url.substring(
          q + 1,
          hash < 0 ? saved.url.length : hash,
        );
        if (!text.contains('{{')) {
          try {
            query.addAll(Uri.splitQueryString(text));
          } catch (_) {
            // A query that does not parse cannot tell examples apart.
          }
        }
      }
      query.removeWhere((k, v) => k.contains('{{') || v.contains('{{'));
    }
    return MockReply._(
      id: e.id,
      name: e.name,
      status: e.statusCode < 100 || e.statusCode > 999 ? 200 : e.statusCode,
      reason: e.statusText,
      headers: headers,
      body: e.body,
      query: query,
      templated: templated,
      usesBody:
          templated &&
          (e.body.contains(r'{{$body') ||
              e.headers.any((h) => h.value.contains(r'{{$body'))),
    );
  }

  // The body is stored as decoded text and sent with its own length, so
  // these would describe a transfer that is not happening.
  static const _dropped = {
    'content-length',
    'content-encoding',
    'transfer-encoding',
    'connection',
    'keep-alive',
  };

  static ({List<String?> segments, List<String?> names}) _pathOf(
    String url,
    Map<String, String> vars,
  ) {
    var s = url.trim();
    final cut = s.indexOf(RegExp('[?#]'));
    if (cut >= 0) s = s.substring(0, cut);

    // `{{baseUrl}}/pets`: the leading variable is where the API runs.
    final lead = _leadingVar.firstMatch(s);
    if (lead != null) {
      s = s.substring(lead.end);
    } else {
      final scheme = s.indexOf('://');
      if (scheme >= 0) {
        final slash = s.indexOf('/', scheme + 3);
        s = slash < 0 ? '' : s.substring(slash);
      } else if (!s.startsWith('/')) {
        // `api.example.com/pets`, `localhost:3000/pets`: a host, then a path.
        final slash = s.indexOf('/');
        final first = slash < 0 ? s : s.substring(0, slash);
        if (first.contains('.') ||
            first.contains(':') ||
            first.toLowerCase() == 'localhost') {
          s = slash < 0 ? '' : s.substring(slash);
        }
      }
    }

    // Variables with a value are filled in before the path is split, so a
    // base path kept in a variable ("api/v2") becomes its segments.
    s = substituteVars(s, vars);

    final segments = <String?>[];
    final names = <String?>[];
    for (final raw in s.split('/')) {
      if (raw.isEmpty) continue;
      if (raw.startsWith(':') && raw.length > 1) {
        segments.add(null);
        names.add(raw.substring(1));
        continue;
      }
      final brace = _braced.firstMatch(raw);
      if (brace != null) {
        segments.add(null);
        names.add(brace.group(1));
        continue;
      }
      if (raw.contains('{{')) {
        // A variable with no value: any segment matches.
        final v = _anyVar.firstMatch(raw);
        segments.add(null);
        names.add(v?.group(1)?.trim() ?? 'param${segments.length}');
        continue;
      }
      String text;
      try {
        text = Uri.decodeComponent(raw);
      } catch (_) {
        text = raw;
      }
      segments.add(text);
      names.add(null);
    }
    return (segments: segments, names: names);
  }

  static final _leadingVar = RegExp(r'^\{\{[^{}]+\}\}(?=/|$)');
  static final _braced = RegExp(r'^\{([^{}/]+)\}$');
  static final _anyVar = RegExp(r'\{\{([^{}]+)\}\}');
}
