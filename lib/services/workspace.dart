import 'dart:convert';

import '../models/models.dart';
import 'auth_secrets.dart';
import 'secret_fields.dart';

/// Serialized workspace shared between machines / teammates.
///
/// Version 1 files written before globals existed have no `globals` key and
/// still read; newer files stay readable by older apps, which ignore the key.
const workspaceFormatVersion = 1;

/// The whole workspace as JSON text (see [buildWorkspaceExport]).
String buildWorkspaceJson(
  List<CollectionModel> collections,
  List<EnvironmentModel> environments, {
  List<KV> globals = const [],
  bool includeCurrentValues = false,
  bool includeSecrets = false,
}) => buildWorkspaceExport(
  collections,
  environments,
  globals: globals,
  includeCurrentValues: includeCurrentValues,
  includeSecrets: includeSecrets,
).json;

/// The whole workspace as JSON text, and how many secrets were left out
/// of it.
///
/// Variables carry their local current value only when [includeCurrentValues]
/// is set: a workspace is usually shared, and current values are where
/// session tokens end up. For the same reason credentials are written
/// empty unless [includeSecrets] is set: auth credentials and live tokens
/// (see [withoutAuthSecrets]), and everything else the app keeps out of
/// its own files (see `secret_fields.dart`): the values of secret
/// variables, credential headers typed on a request (Authorization, API
/// keys, Cookie) and MQTT and Socket.IO passwords. Values that only name
/// a variable, such as `Bearer {{token}}`, hold no secret and stay. The
/// file still imports as working collections.
({String json, int secretsLeftOut}) buildWorkspaceExport(
  List<CollectionModel> collections,
  List<EnvironmentModel> environments, {
  List<KV> globals = const [],
  bool includeCurrentValues = false,
  bool includeSecrets = false,
}) {
  var leftOut = 0;
  Map<String, dynamic> variable(KV v) {
    final j = v.toJson();
    if (!includeCurrentValues) j.remove('c');
    return j;
  }

  AuthConfig auth(AuthConfig a) {
    final (stripped, n) = withoutAuthSecrets(a);
    leftOut += n;
    return stripped;
  }

  /// [c] as written: a copy without secrets unless they are included.
  CollectionModel written(CollectionModel c) {
    if (includeSecrets) return c;
    final copy = CollectionModel.fromJson(c.toJson())..auth = auth(c.auth);
    for (final f in copy.folders.values) {
      f.auth = auth(f.auth);
    }
    for (final r in copy.requests) {
      r.auth = auth(r.auth);
      for (final e in r.examples) {
        final o = e.originalRequest;
        if (o != null) o.auth = auth(o.auth);
      }
    }
    return copy;
  }

  Map<String, dynamic> collection(CollectionModel c) {
    final j = written(c).toJson();
    if (c.variables.isNotEmpty) {
      j['variables'] = c.variables.map(variable).toList();
    }
    return j;
  }

  final collectionsJson = collections.map(collection).toList();
  final environmentsJson = [
    for (final e in environments)
      {...e.toJson(), 'variables': e.variables.map(variable).toList()},
  ];
  final globalsJson = globals.map(variable).toList();
  if (!includeSecrets) {
    // The JSON above is built from copies, so it can be changed in place.
    leftOut +=
        _leaveOutSecrets(SecretDoc.collections, collectionsJson) +
        _leaveOutSecrets(SecretDoc.environments, {
          'environments': environmentsJson,
        }) +
        _leaveOutSecrets(SecretDoc.globals, globalsJson);
  }

  final json = const JsonEncoder.withIndent('  ').convert({
    'app': 'apiworkbench',
    'format': workspaceFormatVersion,
    'exportedAt': DateTime.now().toIso8601String(),
    'collections': collectionsJson,
    'environments': environmentsJson,
    if (globals.isNotEmpty) 'globals': globalsJson,
  });
  return (json: json, secretsLeftOut: leftOut);
}

/// Empties, in place, every field of [json] that [doc] holds as a
/// credential, except values that only name a variable. Returns how many
/// were left out.
int _leaveOutSecrets(SecretDoc doc, Object json) {
  final found = doc.extract(json);
  doc.fill(json, {
    for (final e in found.entries)
      if (holdsNoSecret(e.value)) e.key: e.value,
  });
  return found.values.where((v) => !holdsNoSecret(v)).length;
}

class WorkspaceImport {
  WorkspaceImport(
    this.collections,
    this.environments, {
    this.globals = const [],
  });

  final List<CollectionModel> collections;
  final List<EnvironmentModel> environments;

  /// Empty for files written before globals were part of the format.
  final List<KV> globals;
}

/// Parses an exported workspace. Throws [FormatException] with a readable
/// message when the file is not an ApiWorkbench export.
WorkspaceImport parseWorkspaceJson(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    throw const FormatException('The file is not valid JSON.');
  }
  if (decoded is! Map<String, dynamic> || decoded['app'] != 'apiworkbench') {
    throw const FormatException(
      'The file is not an ApiWorkbench workspace export.',
    );
  }
  try {
    final format = decoded['format'] as int? ?? 0;
    if (format > workspaceFormatVersion) {
      throw FormatException(
        'This export uses format v$format; this app understands up to '
        'v$workspaceFormatVersion. Update ApiWorkbench.',
      );
    }
    return WorkspaceImport(
      (decoded['collections'] as List<dynamic>? ?? [])
          .map((e) => CollectionModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      (decoded['environments'] as List<dynamic>? ?? [])
          .map((e) => EnvironmentModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      globals: (decoded['globals'] as List<dynamic>? ?? [])
          .map((e) => KV.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  } on TypeError catch (e) {
    // A field of the wrong kind ("method": 1, "requests": {}): an export
    // edited by hand or cut short.
    throw FormatException(
      'The workspace export cannot be read: a field holds the wrong kind '
      'of value ($e).',
    );
  }
}
