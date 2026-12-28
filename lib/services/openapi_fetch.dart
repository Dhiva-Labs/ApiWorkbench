/// Reading an OpenAPI document from a URL or a file, together with the
/// other files its `$ref`s point to (issue #84).
///
/// Nothing here runs on its own: a URL is fetched only when the user asks
/// (import, or "Sync from spec"). What may be read is narrow on purpose:
///
/// - A URL: http or https only, no user name or password in it, at most
///   [SpecLimits.maxBytes], within [SpecLimits.timeout] (body included),
///   at most [SpecLimits.maxRedirects] redirects, never from https down to
///   http, and credentials given in [loadOpenApiFromUrl]'s headers are
///   dropped on a redirect to another origin (see `redirect_policy.dart`).
///   Files it refers to are read only from the same origin, redirects
///   included.
/// - A file: files it refers to are read only from its own folder and the
///   folders below it. Absolute paths, URLs, backslashes and `..` that
///   leaves the folder are refused, and every path is resolved through
///   symbolic links and checked again, so a link cannot lead out either.
/// - Both: at most [SpecLimits.maxFiles] files and [SpecLimits.maxTotalBytes]
///   in all; a file referred to again (also in a cycle) is read once.
///
/// Every reference that is not followed is listed in [SpecBundle.notes],
/// with the reason. The result is one self-contained document: each file
/// read is placed under the root's [bundleKey] and the references to it
/// point there, so the importer and the contract checker only ever see a
/// single document.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'http_reason.dart';
import 'import_report.dart';
import 'openapi_import.dart';
import 'openapi_sync.dart';
import 'redirect_policy.dart';

/// Where a bundled document keeps the files its references were read from.
const bundleKey = 'x-apiworkbench-refs';

/// How much reading a document may take.
class SpecLimits {
  const SpecLimits({
    this.maxBytes = 20 * 1024 * 1024,
    this.maxTotalBytes = 50 * 1024 * 1024,
    this.maxFiles = 100,
    this.maxRedirects = 5,
    this.timeout = const Duration(seconds: 30),
    this.totalTimeout = const Duration(minutes: 2),
  });

  /// One file (the document or one it refers to).
  final int maxBytes;

  /// The document and every file it refers to, together.
  final int maxTotalBytes;

  /// Files read besides the document itself.
  final int maxFiles;
  final int maxRedirects;

  /// For one URL: connecting, redirects and the whole body.
  final Duration timeout;

  /// For a URL and every file it refers to.
  final Duration totalTimeout;
}

/// A document could not be read; [message] says why, for the user.
class SpecFetchException implements Exception {
  SpecFetchException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One document's text and where it was read from.
class SpecText {
  const SpecText(this.text, this.location, this.bytes);

  final String text;

  /// The URL after redirects, or the file's resolved path as a file URI.
  final Uri location;
  final int bytes;
}

/// A document with the files its references point to brought in.
class SpecBundle {
  SpecBundle._({
    required this.document,
    required this.texts,
    required this.notes,
    this.url,
    this.fileName = '',
  });

  /// The decoded document, references to the files read rewritten to
  /// point inside it.
  final Object? document;

  /// The document's text, then each file read, in the order read.
  final List<String> texts;

  /// References that were not followed, and why.
  final List<String> notes;

  /// The address the document was asked for (before redirects), for a URL.
  final Uri? url;

  /// The file's name, for a file.
  final String fileName;

  /// Files read besides the document.
  int get files => texts.length - 1;

  /// SHA-256 of everything read.
  String get sha256 => hashOfTexts(texts);
}

/// Imports [bundle] like `importOpenApiDocument`, adds its notes and records
/// on the collection where it came from (see `stampOpenApiSource`).
ImportReport importOpenApiBundle(
  SpecBundle bundle, {
  ImportReport? into,
  DateTime? at,
}) {
  final before = into?.collections.length ?? 0;
  final report = importOpenApiDocument(bundle.document, into: into);
  for (final c in report.collections.skip(before)) {
    stampOpenApiSource(
      c,
      url: bundle.url,
      fileName: bundle.fileName,
      sha256: bundle.sha256,
      at: at,
    );
  }
  report.notes.addAll(bundle.notes);
  return report;
}

/// Whether [doc] (decoded) has a `$ref` to another file or URL anywhere,
/// so reading it from where it lives would bring more in.
bool hasExternalRefs(Object? doc) {
  var found = false;
  _walk(doc, (ref, _) {
    if (!ref.startsWith('#')) found = true;
    return null;
  });
  return found;
}

// ---- URL --------------------------------------------------------------------

/// Fetches [url] (http or https) and the files on the same origin that its
/// references point to. [newClient] makes the HTTP client, so the app's
/// proxy and CA settings apply; [headers] go with every request on the
/// first origin only.
///
/// Throws [SpecFetchException] when the document cannot be fetched and
/// [FormatException] when it is not JSON or YAML.
Future<SpecBundle> loadOpenApiFromUrl(
  Uri url, {
  HttpClient Function()? newClient,
  Map<String, String> headers = const {},
  SpecLimits limits = const SpecLimits(),
}) async {
  _checkUrl(url);
  final client = (newClient ?? HttpClient.new)();
  Future<SpecBundle> load() async {
    final root = await fetchSpecText(
      url,
      client: client,
      headers: headers,
      limits: limits,
    );
    // When the document moved to another site, the credentials stayed
    // behind and do not go to the files there either.
    final kept = const RedirectCredentialPolicy().filter(
      headers.entries,
      from: url,
      to: root.location,
    );
    final reader = _UrlReader(
      client,
      root.location,
      Map.fromEntries(kept),
      limits,
    );
    final b = await _Bundler(reader, limits).run(root);
    return SpecBundle._(
      document: b.document,
      texts: b.texts,
      notes: b.notes,
      url: url,
    );
  }

  try {
    return await load().timeout(
      limits.totalTimeout,
      onTimeout: () => throw SpecFetchException(
        'Reading $url and the files it refers to took longer than '
        '${limits.totalTimeout.inSeconds} s.',
      ),
    );
  } finally {
    client.close(force: true);
  }
}

void _checkUrl(Uri url) {
  if (!isWebUrl(url)) {
    throw SpecFetchException(
      'Only http:// and https:// addresses can be imported.',
    );
  }
  if (url.userInfo.isNotEmpty) {
    throw SpecFetchException(
      'Addresses with a user name or password in them are not supported.',
    );
  }
}

/// Fetches one document: the rules in the library comment. With
/// [sameOriginAs], a redirect may not leave that origin.
Future<SpecText> fetchSpecText(
  Uri url, {
  required HttpClient client,
  Map<String, String> headers = const {},
  SpecLimits limits = const SpecLimits(),
  Uri? sameOriginAs,
  int? maxBytes,
}) {
  _checkUrl(url);
  client.connectionTimeout = limits.timeout;
  final cap = maxBytes ?? limits.maxBytes;
  final running = _Running();
  final done = _fetch(url, client, headers, limits, sameOriginAs, cap, running);
  return done.timeout(
    limits.timeout,
    onTimeout: () {
      running.abort();
      throw SpecFetchException(
        '$url did not answer within ${limits.timeout.inSeconds} s.',
      );
    },
  );
}

/// The request in flight, so a timeout can stop it.
class _Running {
  HttpClientRequest? request;
  StreamSubscription<List<int>>? body;

  void abort() {
    request?.abort(SpecFetchException('timed out'));
    body?.cancel();
  }
}

Future<SpecText> _fetch(
  Uri url,
  HttpClient client,
  Map<String, String> headers,
  SpecLimits limits,
  Uri? sameOriginAs,
  int cap,
  _Running running,
) async {
  var current = url;
  var sending = [...headers.entries];
  for (var hop = 0; ; hop++) {
    final HttpClientResponse res;
    try {
      final req = await client.getUrl(current);
      running.request = req;
      req.followRedirects = false;
      req.headers.set(
        HttpHeaders.acceptHeader,
        'application/json, application/yaml, text/yaml, */*;q=0.5',
      );
      for (final h in sending) {
        req.headers.set(h.key, h.value);
      }
      res = await req.close();
    } on SpecFetchException {
      rethrow;
    } on Exception catch (e) {
      throw SpecFetchException('$current could not be fetched: ${_why(e)}.');
    } on ArgumentError catch (e) {
      throw SpecFetchException('$current could not be fetched: ${e.message}.');
    }
    if (redirectStatusCodes.contains(res.statusCode)) {
      await _discard(res);
      final location = res.headers.value(HttpHeaders.locationHeader);
      final to = location == null ? null : redirectTarget(current, location);
      if (to == null) {
        throw SpecFetchException(
          '$current redirects to an address that cannot be followed.',
        );
      }
      if (hop + 1 > limits.maxRedirects) {
        throw SpecFetchException(
          '$url redirects more than ${limits.maxRedirects} times.',
        );
      }
      if (isDowngrade(current, to)) {
        throw SpecFetchException(
          '$current redirects from https to plain http ($to); not followed.',
        );
      }
      if (sameOriginAs != null && !sameOrigin(sameOriginAs, to)) {
        throw SpecFetchException(
          '$current redirects to another site ($to); not followed.',
        );
      }
      sending = const RedirectCredentialPolicy().filter(
        sending,
        from: current,
        to: to,
      );
      current = to;
      continue;
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      await _discard(res);
      final reason = httpReason(res.statusCode);
      throw SpecFetchException(
        '$current answered ${res.statusCode}'
        '${reason.isEmpty ? '' : ' $reason'}.',
      );
    }
    if (res.contentLength > cap) {
      await _discard(res);
      throw SpecFetchException(_tooLarge(current, cap));
    }
    final bytes = await _readCapped(
      res,
      cap,
      () => _tooLarge(current, cap),
      running: running,
    );
    return SpecText(
      utf8.decode(bytes, allowMalformed: true),
      current,
      bytes.length,
    );
  }
}

String _why(Object e) => switch (e) {
  SocketException(:final osError?) => osError.message,
  SocketException(:final message) => message,
  HandshakeException() => 'the secure connection failed',
  HttpException(:final message) => message,
  _ => '$e',
};

String _tooLarge(Object what, int cap) =>
    '$what is larger than ${_mb(cap)}, the most that is read.';

String _mb(int bytes) => bytes >= 1024 * 1024
    ? '${(bytes / (1024 * 1024)).toStringAsFixed(bytes % (1024 * 1024) == 0 ? 0 : 1)} MB'
    : '${(bytes / 1024).ceil()} KB';

/// Drops a response body without reading it.
Future<void> _discard(HttpClientResponse res) async {
  try {
    await res.listen(null).cancel();
  } catch (_) {}
}

/// Reads [stream] (decompressed, for a response), stopping as soon as it
/// passes [cap].
Future<Uint8List> _readCapped(
  Stream<List<int>> stream,
  int cap,
  String Function() tooLarge, {
  _Running? running,
}) async {
  final out = BytesBuilder(copy: false);
  final done = Completer<Uint8List>();
  late final StreamSubscription<List<int>> sub;
  sub = stream.listen(
    (chunk) {
      if (out.length + chunk.length > cap) {
        sub.cancel();
        if (!done.isCompleted) {
          done.completeError(SpecFetchException(tooLarge()));
        }
        return;
      }
      out.add(chunk);
    },
    onError: (Object e) {
      if (!done.isCompleted) {
        done.completeError(
          e is SpecFetchException
              ? e
              : SpecFetchException('Reading failed: ${_why(e)}.'),
        );
      }
    },
    onDone: () {
      if (!done.isCompleted) done.complete(out.takeBytes());
    },
    cancelOnError: true,
  );
  running?.body = sub;
  return done.future;
}

class _UrlReader implements _Reader {
  _UrlReader(this.client, this.root, this.headers, this.limits);

  final HttpClient client;
  final Uri root;
  final Map<String, String> headers;
  final SpecLimits limits;

  @override
  ({Uri? target, String? refused}) resolve(Uri from, String docPart) {
    final Uri to;
    try {
      to = from.resolve(docPart);
    } on FormatException {
      return (target: null, refused: 'not a valid address');
    }
    if (!isWebUrl(to)) {
      return (target: null, refused: 'not an http(s) address');
    }
    if (!sameOrigin(root, to)) {
      return (
        target: null,
        refused: 'on another site; only the same site is read',
      );
    }
    return (target: _noFragment(to), refused: null);
  }

  @override
  Future<SpecText> read(Uri target, int cap) async {
    try {
      return await fetchSpecText(
        target,
        client: client,
        headers: headers,
        limits: limits,
        sameOriginAs: root,
        maxBytes: cap,
      );
    } on SpecFetchException catch (e) {
      throw _Refused(_lower(e.message));
    }
  }
}

// ---- file -------------------------------------------------------------------

/// Reads the document in the file at [path] and the files its references
/// point to inside the file's folder tree. [text] is the file's content when
/// it was already read (a picked file); it is read from [path] otherwise.
/// When the folder cannot be read (a sandboxed file picker may hand over
/// only the one file), the references are listed as not followed.
///
/// Throws [SpecFetchException] when the document cannot be read and
/// [FormatException] when it is not JSON or YAML.
Future<SpecBundle> loadOpenApiFromFile(
  String path, {
  String? text,
  SpecLimits limits = const SpecLimits(),
}) async {
  String? canonical;
  try {
    canonical = File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    canonical = null;
  }
  final SpecText root;
  if (text != null) {
    root = SpecText(
      text,
      Uri.file(canonical ?? p.absolute(path)),
      utf8.encode(text).length,
    );
  } else {
    if (canonical == null) {
      throw SpecFetchException('${p.basename(path)} could not be read.');
    }
    root = await _readFile(canonical, limits.maxBytes);
  }
  final reader = _FileReader(canonical == null ? null : p.dirname(canonical));
  final b = await _Bundler(reader, limits).run(root);
  return SpecBundle._(
    document: b.document,
    texts: b.texts,
    notes: b.notes,
    fileName: p.basename(path),
  );
}

/// [text] (a document whose file has no usable path, as some pickers hand
/// over) as a bundle; its references to other files are listed as not
/// followed.
Future<SpecBundle> openApiBundleFromText(
  String text, {
  String fileName = '',
}) async {
  final root = SpecText(
    text,
    Uri.file(p.join(p.current, fileName.isEmpty ? 'openapi' : fileName)),
    utf8.encode(text).length,
  );
  final b = await _Bundler(_FileReader(null), const SpecLimits()).run(root);
  return SpecBundle._(
    document: b.document,
    texts: b.texts,
    notes: b.notes,
    fileName: p.basename(fileName),
  );
}

Future<SpecText> _readFile(String path, int cap) async {
  final f = File(path);
  try {
    if (await f.length() > cap) {
      throw SpecFetchException(_tooLarge(p.basename(path), cap));
    }
    final bytes = await _readCapped(
      f.openRead(),
      cap,
      () => _tooLarge(p.basename(path), cap),
    );
    return SpecText(
      utf8.decode(bytes, allowMalformed: true),
      Uri.file(path),
      bytes.length,
    );
  } on FileSystemException {
    throw SpecFetchException('${p.basename(path)} could not be read.');
  }
}

class _FileReader implements _Reader {
  _FileReader(this.folder);

  /// The document's folder, resolved; null when it could not be.
  final String? folder;

  static final _scheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*:');

  @override
  ({Uri? target, String? refused}) resolve(Uri from, String docPart) {
    if (folder == null) {
      return (
        target: null,
        refused: 'the folder of the file could not be read',
      );
    }
    if (_scheme.hasMatch(docPart)) {
      return (
        target: null,
        refused: docPart.startsWith(RegExp('https?:', caseSensitive: false))
            ? 'URLs are not read for a local file'
            : 'not a relative path',
      );
    }
    String rel;
    try {
      rel = Uri.decodeComponent(docPart);
    } on ArgumentError {
      return (target: null, refused: 'not a valid path');
    } on FormatException {
      // Escapes that are well formed but not UTF-8, such as %ff.
      return (target: null, refused: 'not a valid path');
    }
    if (rel.contains('\\') || rel.contains('\u0000')) {
      return (target: null, refused: 'not a valid path');
    }
    if (rel.startsWith('/') || _scheme.hasMatch(rel)) {
      return (target: null, refused: 'absolute paths are not read');
    }
    final base = p.dirname(from.toFilePath());
    final lexical = p.normalize(p.join(base, rel));
    if (!p.isWithin(folder!, lexical)) {
      return (target: null, refused: "outside the spec's folder");
    }
    final String real;
    try {
      real = File(lexical).resolveSymbolicLinksSync();
    } on FileSystemException {
      return (target: null, refused: 'not found');
    }
    if (!p.isWithin(folder!, real)) {
      return (target: null, refused: "links to outside the spec's folder");
    }
    if (FileSystemEntity.typeSync(real, followLinks: false) !=
        FileSystemEntityType.file) {
      return (target: null, refused: 'not a file');
    }
    return (target: Uri.file(real), refused: null);
  }

  @override
  Future<SpecText> read(Uri target, int cap) async {
    try {
      // The resolved path that was checked, not the one written in the
      // reference.
      return await _readFile(target.toFilePath(), cap);
    } on SpecFetchException catch (e) {
      throw _Refused(_lower(e.message));
    }
  }
}

// ---- bundling ---------------------------------------------------------------

/// What the bundler needs from a place documents live.
abstract class _Reader {
  /// The document a reference's file part points to from [from], or why it
  /// may not be read.
  ({Uri? target, String? refused}) resolve(Uri from, String docPart);

  /// Reads [target] (at most [cap] bytes); throws [_Refused].
  Future<SpecText> read(Uri target, int cap);
}

class _Refused implements Exception {
  _Refused(this.reason);
  final String reason;
}

String _lower(String s) => s.isEmpty
    ? s
    : s[0].toLowerCase() + s.substring(1).replaceAll(RegExp(r'\.$'), '');

Uri _noFragment(Uri u) => u.hasFragment ? u.removeFragment() : u;

class _Doc {
  _Doc(this.key, this.location, this.value);

  /// Null for the root, `f1`, `f2`, ... for the others.
  final String? key;
  final Uri location;
  final Object? value;
}

class _Bundled {
  _Bundled(this.document, this.texts, this.notes);
  final Object? document;
  final List<String> texts;
  final List<String> notes;
}

class _Bundler {
  _Bundler(this.reader, this.limits);

  final _Reader reader;
  final SpecLimits limits;

  /// Document location → the document.
  final docs = <String, _Doc>{};
  final texts = <String>[];

  /// Reference as written → why it was not followed. Insertion order.
  final refused = <String, String>{};
  int total = 0;
  late Uri rootLocation;

  Future<_Bundled> run(SpecText root) async {
    final value = decodeJsonOrYaml(root.text);
    rootLocation = _noFragment(root.location);
    texts.add(root.text);
    total = root.bytes;
    final rootDoc = _Doc(null, rootLocation, value);
    docs['$rootLocation'] = rootDoc;

    // Read every file reachable through references, breadth first. Each is
    // read once, so references in a cycle end.
    final queue = [rootDoc];
    while (queue.isNotEmpty) {
      final doc = queue.removeAt(0);
      final wanted = <String>[];
      _walk(doc.value, (ref, _) {
        if (!ref.startsWith('#')) wanted.add(ref);
        return null;
      });
      for (final ref in wanted) {
        final next = await _load(ref, doc);
        if (next != null) queue.add(next);
      }
    }

    // Then rewrite every reference to a file that was read.
    final files = <String, Object?>{};
    Object? rootValue;
    for (final doc in docs.values) {
      final rewritten = _walk(doc.value, (ref, _) => _rewrite(ref, doc));
      if (doc.key == null) {
        rootValue = rewritten;
      } else {
        files[doc.key!] = rewritten;
      }
    }
    if (files.isNotEmpty && rootValue is Map) {
      rootValue[bundleKey] = files;
    }
    return _Bundled(rootValue, texts, _notes());
  }

  (String, String) _split(String ref) {
    final hash = ref.indexOf('#');
    return hash < 0
        ? (ref, '')
        : (ref.substring(0, hash), ref.substring(hash + 1));
  }

  Future<_Doc?> _load(String ref, _Doc from) async {
    final (docPart, _) = _split(ref);
    if (docPart.isEmpty) return null;
    final r = reader.resolve(from.location, docPart);
    final target = r.target;
    if (target == null) {
      refused.putIfAbsent(ref, () => r.refused!);
      return null;
    }
    if (docs.containsKey('$target') || '$target' == '$rootLocation') {
      return null;
    }
    if (docs.length - 1 >= limits.maxFiles) {
      refused.putIfAbsent(
        ref,
        () => 'more than ${limits.maxFiles} files are referenced',
      );
      return null;
    }
    final left = limits.maxTotalBytes - total;
    final cap = left < limits.maxBytes ? left : limits.maxBytes;
    if (cap <= 0) {
      refused.putIfAbsent(ref, () => _totalCap());
      return null;
    }
    final SpecText text;
    try {
      text = await reader.read(target, cap);
    } on _Refused catch (e) {
      refused.putIfAbsent(
        ref,
        () => cap < limits.maxBytes && e.reason.contains('larger than')
            ? _totalCap()
            : e.reason,
      );
      return null;
    }
    final Object? value;
    try {
      value = decodeJsonOrYaml(text.text);
    } on FormatException {
      refused.putIfAbsent(ref, () => 'not JSON or YAML');
      return null;
    }
    total += text.bytes;
    texts.add(text.text);
    final doc = _Doc('f${docs.length}', _noFragment(text.location), value);
    docs['$target'] = doc;
    return doc;
  }

  String _totalCap() =>
      'all files together would pass ${_mb(limits.maxTotalBytes)}';

  /// [ref], written in [doc], as a reference inside the bundle; null leaves
  /// it as it is.
  String? _rewrite(String ref, _Doc doc) {
    final (docPart, fragment) = _split(ref);
    // A plain-name fragment ($anchor) cannot be followed here.
    if (fragment.isNotEmpty && !fragment.startsWith('/')) return null;
    _Doc? target;
    if (docPart.isEmpty) {
      target = doc;
    } else {
      final r = reader.resolve(doc.location, docPart);
      if (r.target == null) return null;
      target = '${r.target}' == '$rootLocation'
          ? docs['$rootLocation']
          : docs['${r.target}'];
    }
    if (target == null) return null;
    if (target.key == null) return docPart.isEmpty ? null : '#$fragment';
    return '#/$bundleKey/${target.key}$fragment';
  }

  List<String> _notes() {
    if (refused.isEmpty) return const [];
    const shown = 8;
    final lines = [
      for (final e in refused.entries.take(shown)) '${e.key} (${e.value})',
    ];
    final more = refused.length > shown
        ? '; and ${refused.length - shown} more'
        : '';
    return [
      '${refused.length} ${refused.length == 1 ? 'reference was' : 'references were'} '
          'not read: ${lines.join('; ')}$more.',
    ];
  }
}

// ---- walking references -----------------------------------------------------

/// Keys whose value is data (examples and defaults), never references.
const _dataKeys = {'example', 'default', 'enum', 'const', 'value'};

/// Keys whose value maps names (property names, status codes, media types,
/// component names, ...) to objects, so its keys are never keywords.
const _nameMaps = {
  'properties',
  'patternProperties',
  'dependentSchemas',
  r'$defs',
  'definitions',
  'paths',
  'webhooks',
  'x-webhooks',
  'callbacks',
  'schemas',
  'responses',
  'parameters',
  'examples',
  'requestBodies',
  'headers',
  'securitySchemes',
  'links',
  'pathItems',
  'content',
  'encoding',
  'variables',
};

/// Copies [node], replacing every `$ref` string with what [visit] returns
/// for it (null keeps it). Example values, defaults, enums and extensions
/// (`x-...`) are data and are copied as they are, references and all.
Object? _walk(Object? node, String? Function(String ref, bool mapping) visit) {
  Object? any(Object? n, {bool names = false}) {
    if (n is List) return [for (final x in n) any(x)];
    if (n is! Map) return n;
    final out = <String, dynamic>{};
    for (final e in n.entries) {
      final k = '${e.key}';
      final v = e.value;
      if (names) {
        out[k] = any(v);
      } else if (k == r'$ref' && v is String) {
        out[k] = visit(v, false) ?? v;
      } else if (_dataKeys.contains(k) ||
          (k == 'examples' && v is List) ||
          (k.startsWith('x-') && k != 'x-webhooks')) {
        out[k] = v;
      } else if (k == 'discriminator' && v is Map) {
        out[k] = _discriminator(v, visit);
      } else {
        out[k] = any(v, names: _nameMaps.contains(k) && v is Map);
      }
    }
    return out;
  }

  return any(node);
}

/// A discriminator's `mapping` values may be references (`#/...`,
/// `pets.yaml#/Dog`) or plain schema names.
Map<String, dynamic> _discriminator(
  Map d,
  String? Function(String ref, bool mapping) visit,
) => {
  for (final e in d.entries)
    '${e.key}': e.key == 'mapping' && e.value is Map
        ? {
            for (final m in (e.value as Map).entries)
              '${m.key}':
                  m.value is String && '${m.value}'.contains(RegExp('[#/.]'))
                  ? visit('${m.value}', true) ?? m.value
                  : m.value,
          }
        : e.value,
};
