/// What Dhiva Cloud sync uploads for a collection, an environment and the
/// globals, and how a copy that comes back from the cloud is merged into
/// the one on this device.
///
/// Uploaded content is the secret-free form, built from the same two
/// layers as the rest of the app: the workspace export's
/// [withoutAuthSecrets] (credentials and live OAuth tokens out of every
/// auth, values that only name a `{{variable}}` kept), then
/// `secret_fields.dart`'s walk of everything the data folder keeps in the
/// keychain instead (credential headers, protocol passwords, secret
/// variables). On top of that, sync leaves out what belongs to this device
/// only: current values of variables, script trust, and credential rows of
/// gRPC metadata and saved example responses (`Set-Cookie` included).
/// Cookies and history are never read here at all.
///
/// Merging goes the other way: a credential the incoming copy has blank
/// keeps this device's value, current values stay, and scripts that
/// changed wait for the person's yes before they run, as after an import.
///
/// Pure Dart, no Flutter.
library;

import 'package:uuid/uuid.dart';

import '../../models/models.dart';
import '../auth_secrets.dart';
import '../scripting/script_trust.dart';
import '../secret_fields.dart';

/// A collection as Dhiva Cloud sync uploads it.
Map<String, Object?> collectionForCloud(CollectionModel c) {
  // The workspace export's copy: no credentials or live tokens in any
  // auth, values that only name a variable kept.
  final copy = CollectionModel.fromJson(
    deepCopyJson(c.toJson())! as Map<String, dynamic>,
  );
  AuthConfig strip(AuthConfig a) => withoutAuthSecrets(a).$1;
  copy.auth = strip(copy.auth);
  for (final f in copy.folders.values) {
    f.auth = strip(f.auth);
  }
  for (final r in copy.requests) {
    r.auth = strip(r.auth);
    for (final e in r.examples) {
      final o = e.originalRequest;
      if (o != null) o.auth = strip(o.auth);
    }
  }
  final json = deepCopyJson(copy.toJson())! as Map<String, dynamic>;
  // Then everything the data folder keeps in the keychain instead. A field
  // that only names a variable holds no secret and goes back in, so the
  // collection still works on another device.
  final found = collectionSecrets(json);
  final out = withoutSecrets(json);
  fillCollection(out, {
    for (final e in found.entries)
      if (e.value.isNotEmpty && namesOnlyAVariable(e.value)) e.key: e.value,
  });
  // What belongs to this device only.
  out.remove('untrusted');
  _variablesForCloud(out['variables']);
  for (final r in _maps(out['requests'])) {
    _requestForCloud(r);
  }
  return out;
}

/// An environment as Dhiva Cloud sync uploads it: secret variables carry
/// no value, and no variable its current value.
Map<String, Object?> environmentForCloud(EnvironmentModel e) {
  final out = deepCopyJson(e.toJson())! as Map<String, dynamic>;
  _variablesForCloud(out['variables']);
  return out;
}

/// The globals as Dhiva Cloud sync uploads them, like an environment's
/// variables.
Map<String, Object?> globalsForCloud(List<KV> globals) {
  final out = <String, Object?>{
    'variables': deepCopyJson([for (final v in globals) v.toJson()]),
  };
  _variablesForCloud(out['variables']);
  return out;
}

/// The collection [id] made from the cloud's [content], merged over
/// [local], this device's copy if it has one.
///
/// A credential the cloud's copy has blank (every one, since none is
/// uploaded) keeps [local]'s value, and so do live OAuth tokens and
/// current values. A new collection with scripts, or one whose scripts
/// changed, is untrusted: they run once the person allows them.
CollectionModel collectionFromCloud(
  String id,
  Map<String, Object?> content, {
  CollectionModel? local,
}) {
  final json = deepCopyJson(content)! as Map<String, dynamic>;
  json['id'] = id;
  // Trust is decided on this device, never by the sender.
  json.remove('untrusted');
  for (final r in _maps(json['requests'])) {
    _dropRequestTrust(r);
  }
  if (local != null) {
    final mine = deepCopyJson(local.toJson())! as Map<String, dynamic>;
    fillCollection(json, collectionSecrets(mine));
    _keepCredentialRows(json, mine);
  }
  final c = CollectionModel.fromJson(json);
  if (local == null) {
    c.untrusted = collectionScriptCount(c) > 0;
    return c;
  }
  _keepAuth(c.auth, local.auth);
  for (final e in c.folders.entries) {
    final mine = local.folders[e.key];
    if (mine != null) _keepAuth(e.value.auth, mine.auth);
  }
  final mineById = {for (final r in local.requests) r.id: r};
  for (final r in c.requests) {
    final mine = mineById[r.id];
    if (mine == null) continue;
    _keepAuth(r.auth, mine.auth);
    r.untrustedScripts = mine.untrustedScripts;
    final examples = {for (final e in mine.examples) e.id: e};
    for (final e in r.examples) {
      final o = e.originalRequest;
      final mo = examples[e.id]?.originalRequest;
      if (o != null && mo != null) _keepAuth(o.auth, mo.auth);
    }
  }
  _keepVariableValues(c.variables, local.variables);
  c.untrusted =
      local.untrusted ||
      (collectionScriptCount(c) > 0 && _scripts(c) != _scripts(local));
  return c;
}

/// The environment [id] made from the cloud's [content], keeping [local]'s
/// secret values and current values.
EnvironmentModel environmentFromCloud(
  String id,
  Map<String, Object?> content, {
  EnvironmentModel? local,
}) {
  final e = EnvironmentModel.fromJson(
    deepCopyJson(content)! as Map<String, dynamic>,
  )..id = id;
  if (local != null) _keepVariableValues(e.variables, local.variables);
  return e;
}

/// The globals made from the cloud's [content], keeping [local]'s secret
/// values and current values.
List<KV> globalsFromCloud(
  Map<String, Object?> content, {
  List<KV> local = const [],
}) {
  final vars = [
    for (final row in _maps(deepCopyJson(content['variables'])))
      KV.fromJson(row),
  ];
  _keepVariableValues(vars, local);
  return vars;
}

/// Both sides' globals content in one: every variable of [mine], then those
/// of [theirs] whose names [mine] does not have.
Map<String, Object?> mergeGlobalsContent(
  Map<String, Object?> mine,
  Map<String, Object?> theirs,
) {
  final rows = [..._maps(deepCopyJson(mine['variables']))];
  final names = {for (final r in rows) r['k']};
  for (final r in _maps(deepCopyJson(theirs['variables']))) {
    if (names.add(r['k'])) rows.add(r);
  }
  return {'variables': rows};
}

/// The name of a conflict copy of [name].
String conflictCopyName(Object? name) =>
    '${name is String && name.isNotEmpty ? name : 'Untitled'} (conflict)';

/// The id a request gets in the conflict copy [copyId] of its collection.
/// Copies need their own request ids: saving a request into one collection
/// removes the request with the same id from every other.
String copiedRequestId(String copyId, String requestId) => const Uuid().v5(
  Namespace.url.value,
  'apiworkbench:conflict-copy:$copyId:$requestId',
);

/// Collection [content] as the conflict copy [copyId]: renamed, with its
/// own request ids.
Map<String, Object?> collectionCopyContent(
  Map<String, Object?> content,
  String copyId,
) {
  final out = deepCopyJson(content)! as Map<String, dynamic>;
  out['id'] = copyId;
  out['name'] = conflictCopyName(out['name']);
  for (final r in _maps(out['requests'])) {
    final id = r['id'];
    if (id is String) r['id'] = copiedRequestId(copyId, id);
  }
  return out;
}

/// [c] under the ids of its conflict copy [copyId], so the copy can take
/// [c]'s credentials when it is written.
CollectionModel collectionAsCopy(CollectionModel c, String copyId) {
  final copy = CollectionModel.fromJson(
    deepCopyJson(c.toJson())! as Map<String, dynamic>,
  )..id = copyId;
  for (final r in copy.requests) {
    r.id = copiedRequestId(copyId, r.id);
  }
  return copy;
}

// ------------------------------------------------------------------ upload

void _variablesForCloud(Object? rows) {
  for (final v in _maps(rows)) {
    v.remove('c');
    if (v['s'] == true) v['v'] = '';
  }
}

void _requestForCloud(Map<String, dynamic> r) {
  _dropRequestTrust(r);
  _blankCredentialRows(_protocol(r)?['metadata']);
  for (final e in _maps(r['examples'])) {
    _blankCredentialRows(e['headers']);
    final req = e['request'];
    if (req is Map<String, dynamic>) _requestForCloud(req);
  }
}

void _dropRequestTrust(Map<String, dynamic> r) {
  r.remove('untrustedScripts');
  for (final e in _maps(r['examples'])) {
    final req = e['request'];
    if (req is Map<String, dynamic>) req.remove('untrustedScripts');
  }
}

bool _isCredentialName(String name) =>
    isCredentialHeader(name) || name.trim().toLowerCase() == 'set-cookie';

/// Blanks the values of credential rows (`{k, v}`) such as gRPC metadata
/// and saved response headers, unless they only name a variable.
void _blankCredentialRows(Object? rows) {
  for (final row in _maps(rows)) {
    final name = row['k'];
    final value = row['v'];
    if (name is! String || value is! String || value.isEmpty) continue;
    if (!_isCredentialName(name) || namesOnlyAVariable(value)) continue;
    row['v'] = '';
  }
}

// ------------------------------------------------------------------- merge

/// Fills blank credential rows of [incoming] from the same rows (name and
/// occurrence) of [mine].
void _keepRows(Object? incoming, Object? mine) {
  final local = <String, List<Object?>>{};
  for (final row in _maps(mine)) {
    final name = row['k'];
    if (name is String) {
      local.putIfAbsent(name.trim().toLowerCase(), () => []).add(row['v']);
    }
  }
  final seen = <String, int>{};
  for (final row in _maps(incoming)) {
    final name = row['k'];
    if (name is! String) continue;
    final key = name.trim().toLowerCase();
    final n = seen.update(key, (c) => c + 1, ifAbsent: () => 0);
    final value = row['v'];
    if (!_isCredentialName(name) || (value is String && value.isNotEmpty)) {
      continue;
    }
    final values = local[key];
    if (values != null && n < values.length && values[n] is String) {
      row['v'] = values[n];
    }
  }
}

void _keepCredentialRows(Map<String, dynamic> json, Map<String, dynamic> mine) {
  final mineRequests = {for (final r in _maps(mine['requests'])) r['id']: r};
  for (final r in _maps(json['requests'])) {
    final m = mineRequests[r['id']];
    if (m == null) continue;
    _keepRows(_protocol(r)?['metadata'], _protocol(m)?['metadata']);
    final mineExamples = {for (final e in _maps(m['examples'])) e['id']: e};
    for (final e in _maps(r['examples'])) {
      final me = mineExamples[e['id']];
      if (me == null) continue;
      _keepRows(e['headers'], me['headers']);
      final req = e['request'];
      final mreq = me['request'];
      if (req is Map && mreq is Map) {
        _keepRows(_protocol(req)?['metadata'], _protocol(mreq)?['metadata']);
      }
    }
  }
}

/// Keeps [mine]'s credentials and live OAuth tokens wherever [incoming]
/// has none.
void _keepAuth(AuthConfig incoming, AuthConfig mine) {
  String keep(String theirs, String ours) => theirs.isEmpty ? ours : theirs;
  incoming
    ..bearerToken = keep(incoming.bearerToken, mine.bearerToken)
    ..basicPassword = keep(incoming.basicPassword, mine.basicPassword)
    ..apiKeyValue = keep(incoming.apiKeyValue, mine.apiKeyValue);
  final carriesToken =
      (incoming.params['accessToken'] ?? '').isEmpty &&
      (mine.params['accessToken'] ?? '').isNotEmpty;
  for (final e in mine.params.entries) {
    final k = e.key;
    final secret =
        secretAuthParamKeys.contains(k) ||
        liveOAuth2TokenParams.contains(k) ||
        (carriesToken && (k == 'tokenType' || k == 'expiresAt'));
    if (secret && e.value.isNotEmpty && (incoming.params[k] ?? '').isEmpty) {
      incoming.params[k] = e.value;
    }
  }
}

/// Keeps [mine]'s current values, and the values of secret variables that
/// arrive blank, matching variables by name and occurrence.
void _keepVariableValues(List<KV> incoming, List<KV> mine) {
  final byKey = <String, List<KV>>{};
  for (final v in mine) {
    byKey.putIfAbsent(v.key, () => []).add(v);
  }
  final seen = <String, int>{};
  for (final v in incoming) {
    final n = seen.update(v.key, (c) => c + 1, ifAbsent: () => 0);
    final list = byKey[v.key];
    if (list == null || n >= list.length) continue;
    final m = list[n];
    if (v.secret && v.value.isEmpty) v.value = m.value;
    v.current ??= m.current;
  }
}

/// Every script of [c], in a stable order, to tell whether any changed.
String _scripts(CollectionModel c) {
  final parts = <String>[c.preRequestScript, c.testScript];
  final folders = c.folders.keys.toList()..sort();
  for (final k in folders) {
    final f = c.folders[k]!;
    parts.addAll(['f:$k', f.preRequestScript, f.testScript]);
  }
  final requests = [...c.requests]..sort((a, b) => a.id.compareTo(b.id));
  for (final r in requests) {
    parts.addAll(['r:${r.id}', r.preRequestScript, r.testScript]);
  }
  return parts.join('\u0000');
}

// ----------------------------------------------------------------- helpers

Map<dynamic, dynamic>? _protocol(Map<dynamic, dynamic> request) {
  final p = request['protocol'];
  return p is Map ? p : null;
}

Iterable<Map<String, dynamic>> _maps(Object? list) =>
    list is List ? list.whereType<Map<String, dynamic>>() : const [];
