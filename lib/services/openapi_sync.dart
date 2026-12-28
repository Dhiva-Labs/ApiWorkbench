/// Keeping a collection in step with the OpenAPI document it was imported
/// from (issue #84): what the import recorded, and "Sync from spec", which
/// compares a fresh import with the collection and applies the difference
/// without touching what the user changed.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/models.dart';
import 'collection_diff.dart';
import 'redirect_policy.dart' show isCredentialHeaderName;
import 'version_history.dart';

/// Where requests go whose operation is no longer in the document. Sync
/// never deletes anything.
const removedFromSpecFolder = 'Removed from spec';

/// One request as an OpenAPI import made it.
class ImportedOperation {
  const ImportedOperation({
    required this.op,
    required this.hash,
    this.folder = '',
  });

  /// The operation it came from, as [openApiOperationKey] writes it.
  final String op;

  /// [openApiRequestHash] of the request as imported.
  final String hash;

  /// The folder the import put it in.
  final String folder;

  Map<String, dynamic> toJson() => {
    'op': op,
    'hash': hash,
    if (folder.isNotEmpty) 'folder': folder,
  };

  static ImportedOperation? fromJson(Object? j) {
    if (j is! Map) return null;
    final op = j['op'];
    final hash = j['hash'];
    if (op is! String || hash is! String || op.isEmpty) return null;
    final folder = j['folder'];
    return ImportedOperation(
      op: op,
      hash: hash,
      folder: folder is String ? folder : '',
    );
  }
}

/// The typed view of [CollectionModel.openApiSource].
class OpenApiSource {
  OpenApiSource({
    this.url = '',
    this.fileName = '',
    this.sha256 = '',
    this.format = '',
    this.importedAt,
    Map<String, ImportedOperation>? requests,
  }) : requests = requests ?? {};

  /// The http(s) address the document was fetched from, without any user
  /// name or password. Empty for a file or pasted text.
  String url;

  /// The file's name, never its folder. Empty for a URL or pasted text.
  String fileName;

  /// SHA-256 of everything read: the document and the files it refers to.
  String sha256;

  /// e.g. `OpenAPI 3.1`.
  String format;
  DateTime? importedAt;

  /// Request id → how it was imported.
  final Map<String, ImportedOperation> requests;

  bool get isUrl => url.isNotEmpty;

  /// [c]'s source, or null when it was not imported from a document.
  static OpenApiSource? of(CollectionModel c) {
    final j = c.openApiSource;
    return j == null ? null : OpenApiSource.fromJson(j);
  }

  void writeTo(CollectionModel c) => c.openApiSource = toJson();

  Map<String, dynamic> toJson() => {
    if (url.isNotEmpty) 'url': url,
    if (fileName.isNotEmpty) 'file': fileName,
    if (sha256.isNotEmpty) 'sha256': sha256,
    if (format.isNotEmpty) 'format': format,
    if (importedAt != null) 'importedAt': importedAt!.toUtc().toIso8601String(),
    'requests': {for (final e in requests.entries) e.key: e.value.toJson()},
  };

  /// Reads what [toJson] wrote; anything malformed is left out rather than
  /// failing, so an odd value in a workspace file cannot break loading.
  factory OpenApiSource.fromJson(Map<String, dynamic> j) {
    String text(String k) => j[k] is String ? j[k] as String : '';
    final raw = j['requests'];
    return OpenApiSource(
      url: text('url'),
      fileName: text('file'),
      sha256: text('sha256'),
      format: text('format'),
      importedAt: DateTime.tryParse(text('importedAt')),
      requests: {
        if (raw is Map)
          for (final e in raw.entries)
            '${e.key}': ?ImportedOperation.fromJson(e.value),
      },
    );
  }
}

/// [url] fit to keep with a collection (which may be exported and shared):
/// no user name or password, and no query parameter whose name says it is
/// a credential (`token`, `api_key`, `X-Amz-Signature`, ... by the rules
/// of [isCredentialHeaderName]). A sync asks for them again.
String sourceUrlToKeep(Uri url) {
  String? query;
  if (url.hasQuery) {
    final kept = [
      for (final part in url.query.split('&'))
        if (part.isNotEmpty && !isCredentialHeaderName(_queryName(part))) part,
    ];
    query = kept.isEmpty ? null : kept.join('&');
  }
  return Uri(
    scheme: url.scheme.toLowerCase(),
    host: url.host,
    port: url.hasPort ? url.port : null,
    path: url.path,
    query: query,
  ).toString();
}

String _queryName(String part) {
  final eq = part.indexOf('=');
  final raw = eq < 0 ? part : part.substring(0, eq);
  try {
    return Uri.decodeQueryComponent(raw);
  } on ArgumentError {
    return raw;
  } on FormatException {
    // Escapes that are well formed but not UTF-8, such as %ff.
    return raw;
  }
}

/// Records where [c] (a collection an OpenAPI import just made) came from.
/// The importer already listed its requests; this adds the address or file
/// name, the hash of what was read and the time.
void stampOpenApiSource(
  CollectionModel c, {
  Uri? url,
  String fileName = '',
  String sha256 = '',
  DateTime? at,
}) {
  final s = OpenApiSource.of(c) ?? OpenApiSource();
  s.url = url == null ? '' : sourceUrlToKeep(url);
  s.fileName = url == null ? _baseName(fileName) : '';
  s.sha256 = sha256;
  s.importedAt = at ?? DateTime.now();
  s.writeTo(c);
}

String _baseName(String path) {
  final parts = path.split(RegExp(r'[/\\]'));
  return parts.isEmpty ? path : parts.last;
}

/// SHA-256 (hex) of [texts] taken together, in order.
String hashOfTexts(Iterable<String> texts) {
  final all = BytesBuilder(copy: false);
  for (final t in texts) {
    final bytes = utf8.encode(t);
    all
      ..add(utf8.encode('${bytes.length}:'))
      ..add(bytes);
  }
  return sha256.convert(all.takeBytes()).toString();
}

/// The key an operation is matched by between imports: `GET /pets/{}` (path
/// parameter names left out, so renaming one is not a new operation), or
/// `WEBHOOK newPet POST` for a webhook.
String openApiOperationKey(String method, String path, {bool webhook = false}) {
  final m = method.toUpperCase();
  if (webhook) return 'WEBHOOK $path $m';
  return '$m ${path.replaceAll(RegExp(r'\{[^{}]*\}'), '{}')}';
}

/// Auth params an OpenAPI import sets; others (tokens a flow fetched, and
/// secrets) are the user's.
const _importedAuthParams = {
  'grant_type',
  'authUrl',
  'accessTokenUrl',
  'refreshTokenUrl',
  'scope',
  'addTokenTo',
  'headerPrefix',
};

/// A hash of the parts of [r] an OpenAPI import writes: name, method, URL,
/// params, path variables, headers, body, form fields, auth settings (not
/// secrets), description and response examples. Ids, the folder, tests,
/// scripts, captures and settings are left out, so adding a test or moving
/// the request does not count as editing it.
String openApiRequestHash(RequestModel r) {
  List<Object?> rows(List<KV> l) => [
    for (final kv in l)
      [kv.key, kv.value, kv.enabled, kv.isFile, kv.description],
  ];
  final a = r.auth;
  final j = [
    r.name,
    r.method,
    r.url,
    rows(r.params),
    rows(r.pathVariables),
    rows(r.headers),
    r.bodyType.name,
    r.body,
    rows(r.formFields),
    [
      a.type.name,
      a.apiKeyName,
      a.apiKeyInHeader,
      {
        for (final k in a.params.keys.toList()..sort())
          if (_importedAuthParams.contains(k)) k: a.params[k],
      },
    ],
    r.description,
    [
      for (final e in r.examples)
        [e.name, e.statusCode, e.statusText, rows(e.headers), e.body],
    ],
  ];
  return sha256.convert(utf8.encode(jsonEncode(j))).toString().substring(0, 32);
}

// ---- plan -------------------------------------------------------------------

enum OpenApiSyncKind {
  /// In the document, not in the collection: added.
  added,

  /// Changed in the document and not edited here: updated.
  updated,

  /// Changed in the document but edited here since the import: kept as it
  /// is unless the user asks to replace it.
  editedLocally,

  /// No longer in the document: moved to [removedFromSpecFolder].
  removed,
}

/// One operation that sync would change, or that it leaves alone because
/// it was edited.
class OpenApiSyncItem {
  const OpenApiSyncItem(
    this.kind,
    this.op, {
    this.current,
    this.incoming,
    this.contentChanged = true,
  });

  final OpenApiSyncKind kind;
  final String op;

  /// False when only the operation's tag (so the request's folder) changed:
  /// the request itself is left as it is and only moves.
  final bool contentChanged;

  /// The collection's request (null for [OpenApiSyncKind.added]).
  final RequestModel? current;

  /// The document's version (null for [OpenApiSyncKind.removed]).
  final RequestModel? incoming;

  String get name => (incoming ?? current)!.name;

  /// What would change in the request, field by field (nothing when it
  /// only moves).
  List<FieldChange> get changes =>
      contentChanged && current != null && incoming != null
      ? diffRequests(current!, incoming!)
      : const [];
}

/// What "Sync from spec" would do to a collection. Made by
/// [planOpenApiSync]; nothing changes until [applyOpenApiSync].
class OpenApiSyncPlan {
  OpenApiSyncPlan._(this.fresh, this.items, this.unchanged, this.keptDeleted);

  /// The new import the plan compares with.
  final CollectionModel fresh;
  final List<OpenApiSyncItem> items;

  /// Operations that did not change in the document.
  final int unchanged;

  /// Operations still in the document whose request was deleted here; they
  /// stay deleted.
  final List<String> keptDeleted;

  List<OpenApiSyncItem> of(OpenApiSyncKind k) => [
    for (final i in items)
      if (i.kind == k) i,
  ];

  List<OpenApiSyncItem> get added => of(OpenApiSyncKind.added);
  List<OpenApiSyncItem> get updated => of(OpenApiSyncKind.updated);
  List<OpenApiSyncItem> get editedLocally => of(OpenApiSyncKind.editedLocally);
  List<OpenApiSyncItem> get removed => of(OpenApiSyncKind.removed);

  /// Nothing to apply (edited requests alone change nothing by default).
  bool get isEmpty =>
      items.every((i) => i.kind == OpenApiSyncKind.editedLocally);

  String get summary {
    String n(int count, String what) =>
        '$count operation${count == 1 ? '' : 's'} $what';
    final parts = [
      if (added.isNotEmpty) n(added.length, 'added'),
      if (updated.isNotEmpty) n(updated.length, 'changed'),
      if (removed.isNotEmpty) n(removed.length, 'removed'),
      if (editedLocally.isNotEmpty) '${editedLocally.length} edited here kept',
    ];
    return parts.isEmpty ? 'No changes' : parts.join(', ');
  }
}

/// Compares [current] (a collection with an [OpenApiSource]) with [fresh],
/// a new import of the same document. Requests are matched by operation:
///
/// - an operation only in [fresh] is added;
/// - one that changed in the document is updated when its request still
///   hashes as imported, and is reported as edited otherwise (also when its
///   id is in [editedElsewhere], e.g. open in a tab with unsaved changes);
/// - one gone from the document is moved to [removedFromSpecFolder];
/// - one whose request was deleted here stays deleted.
OpenApiSyncPlan planOpenApiSync(
  CollectionModel current,
  CollectionModel fresh, {
  Set<String> editedElsewhere = const {},
}) {
  final src = OpenApiSource.of(current) ?? OpenApiSource();
  final freshSrc = OpenApiSource.of(fresh) ?? OpenApiSource();
  final byId = {for (final r in current.requests) r.id: r};
  final tracked = <String, (String, ImportedOperation)>{
    for (final e in src.requests.entries) e.value.op: (e.key, e.value),
  };

  final items = <OpenApiSyncItem>[];
  final keptDeleted = <String>[];
  final seen = <String>{};
  var unchanged = 0;
  for (final r in fresh.requests) {
    final imported = freshSrc.requests[r.id];
    if (imported == null) continue;
    final op = imported.op;
    seen.add(op);
    final t = tracked[op];
    if (t == null) {
      items.add(OpenApiSyncItem(OpenApiSyncKind.added, op, incoming: r));
      continue;
    }
    final (id, was) = t;
    final mine = byId[id];
    if (mine == null) {
      keptDeleted.add(op);
      continue;
    }
    final contentChanged = imported.hash != was.hash;
    final moved = imported.folder != was.folder && mine.folder == was.folder;
    if (!contentChanged && !moved) {
      unchanged++;
      continue;
    }
    final edited =
        editedElsewhere.contains(id) ||
        (contentChanged && openApiRequestHash(mine) != was.hash);
    items.add(
      OpenApiSyncItem(
        edited ? OpenApiSyncKind.editedLocally : OpenApiSyncKind.updated,
        op,
        current: mine,
        incoming: r,
        contentChanged: contentChanged,
      ),
    );
  }
  for (final e in src.requests.entries) {
    final op = e.value.op;
    if (seen.contains(op)) continue;
    final mine = byId[e.key];
    if (mine == null) continue;
    items.add(OpenApiSyncItem(OpenApiSyncKind.removed, op, current: mine));
  }
  return OpenApiSyncPlan._(fresh, items, unchanged, keptDeleted);
}

/// What [applyOpenApiSync] did.
class OpenApiSyncResult {
  const OpenApiSyncResult({
    this.added = 0,
    this.updated = 0,
    this.kept = 0,
    this.removed = 0,
    this.variables = 0,
  });

  final int added;
  final int updated;

  /// Edited requests left as they were.
  final int kept;

  /// Requests moved to [removedFromSpecFolder].
  final int removed;

  /// Variables the document added.
  final int variables;

  String get summary {
    String n(int count, String what) =>
        '$count request${count == 1 ? '' : 's'} $what';
    final parts = [
      if (added > 0) n(added, 'added'),
      if (updated > 0) n(updated, 'updated'),
      if (removed > 0) n(removed, 'moved to "$removedFromSpecFolder"'),
      if (kept > 0) n(kept, 'kept because you edited them'),
      if (variables > 0) '$variables new variable${variables == 1 ? '' : 's'}',
    ];
    return parts.isEmpty ? 'Already up to date' : parts.join(', ');
  }
}

/// Applies [plan] to [c] in place. Edited requests are replaced only when
/// their operation is in [replaceEdited]. The collection's auth, scripts and
/// existing variable values are never changed; variables the document
/// added are. [source] (address or file name, hash, time) replaces the
/// recorded one, with the request list rebuilt.
OpenApiSyncResult applyOpenApiSync(
  CollectionModel c,
  OpenApiSyncPlan plan, {
  Set<String> replaceEdited = const {},
  OpenApiSource? source,
}) {
  final src = OpenApiSource.of(c) ?? OpenApiSource();
  final freshSrc = OpenApiSource.of(plan.fresh) ?? OpenApiSource();
  final next = source ?? src;
  final requests = Map.of(src.requests);
  var added = 0, updated = 0, kept = 0, removed = 0;

  for (final item in plan.items) {
    switch (item.kind) {
      case OpenApiSyncKind.added:
        final r = item.incoming!;
        _insert(c, r);
        requests[r.id] = freshSrc.requests[r.id]!;
        added++;
      case OpenApiSyncKind.updated || OpenApiSyncKind.editedLocally:
        if (item.kind == OpenApiSyncKind.editedLocally &&
            !replaceEdited.contains(item.op)) {
          kept++;
          continue;
        }
        final mine = item.current!;
        final incoming = item.incoming!;
        final imported = freshSrc.requests[incoming.id]!;
        final was = src.requests[mine.id];
        final userMoved = was != null && mine.folder != was.folder;
        // A tag change alone moves the request and keeps the user's edits.
        if (item.contentChanged) _overwrite(mine, incoming);
        if (!userMoved) mine.folder = incoming.folder;
        requests[mine.id] = imported;
        updated++;
      case OpenApiSyncKind.removed:
        final mine = item.current!;
        mine.folder = removedFromSpecFolder;
        requests.remove(mine.id);
        removed++;
    }
  }
  if (removed > 0) {
    c.folders.putIfAbsent(
      removedFromSpecFolder,
      () => FolderMeta(
        description:
            'Requests whose operation is no longer in the OpenAPI document. '
            'Sync never deletes them; delete them yourself when you no '
            'longer need them.',
      ),
    );
  }
  // Folder descriptions and variables the document added; the user's own
  // values and settings stay.
  for (final e in plan.fresh.folders.entries) {
    if (c.requests.any((r) => r.folder == e.key)) {
      c.folders.putIfAbsent(e.key, () => e.value);
    }
  }
  var variables = 0;
  for (final v in plan.fresh.variables) {
    if (v.key.isEmpty || c.variables.any((x) => x.key == v.key)) continue;
    c.variables.add(v.clone());
    variables++;
  }

  next.requests
    ..clear()
    ..addAll(requests);
  if (freshSrc.format.isNotEmpty) next.format = freshSrc.format;
  next.writeTo(c);
  return OpenApiSyncResult(
    added: added,
    updated: updated,
    kept: kept,
    removed: removed,
    variables: variables,
  );
}

/// A sync was not applied because the version before it could not be
/// saved.
class OpenApiSyncException implements Exception {
  OpenApiSyncException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// [applyOpenApiSync] after saving a version of [c] in [history], so the
/// sync can be undone from Version history. When that version cannot be
/// saved (a full disk), nothing changes and [OpenApiSyncException] is
/// thrown.
Future<OpenApiSyncResult> applyOpenApiSyncWithHistory(
  CollectionHistory history,
  CollectionModel c,
  OpenApiSyncPlan plan, {
  Set<String> replaceEdited = const {},
  OpenApiSource? source,
}) async {
  final saved = await history.snapshotNow(c);
  if (saved == null) {
    throw OpenApiSyncException(
      'The collection could not be saved to Version history first, so the '
      'sync was not applied. Check that there is free disk space.',
    );
  }
  return applyOpenApiSync(
    c,
    plan,
    replaceEdited: replaceEdited,
    source: source,
  );
}

/// Puts [r] after the last request in its folder, or at the end.
void _insert(CollectionModel c, RequestModel r) {
  final at = c.requests.lastIndexWhere((x) => x.folder == r.folder);
  if (at < 0) {
    c.requests.add(r);
  } else {
    c.requests.insert(at + 1, r);
  }
}

/// Writes the parts an import owns from [from] into [to]; its id, folder,
/// tests, scripts, captures and settings stay. Auth secrets stay too when
/// the auth type did not change.
void _overwrite(RequestModel to, RequestModel from) {
  to
    ..name = from.name
    ..method = from.method
    ..url = from.url
    ..params = [for (final kv in from.params) kv.clone()]
    ..pathVariables = [for (final kv in from.pathVariables) kv.clone()]
    ..headers = [for (final kv in from.headers) kv.clone()]
    ..bodyType = from.bodyType
    ..body = from.body
    ..formFields = [for (final kv in from.formFields) kv.clone()]
    ..description = from.description
    ..examples = [for (final e in from.examples) e.clone()];
  final auth = from.auth.clone();
  final old = to.auth;
  if (old.type == auth.type) {
    auth
      ..bearerToken = old.bearerToken
      ..basicUser = old.basicUser
      ..basicPassword = old.basicPassword
      ..apiKeyValue = old.apiKeyValue;
    for (final e in old.params.entries) {
      if (!_importedAuthParams.contains(e.key)) {
        auth.params.putIfAbsent(e.key, () => e.value);
      }
    }
  }
  to.auth = auth;
}
