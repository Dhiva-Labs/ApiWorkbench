import 'dart:io';

import '../models/models.dart';
import '../services/data_files.dart';
import '../services/openapi_fetch.dart';
import '../services/openapi_import.dart';
import '../services/postman_import.dart';
import 'errors.dart';
import 'options.dart' show DocsOptions, MockOptions, RunOptions;

/// Everything a run needs, read from the files the command line names.
class LoadedRun {
  LoadedRun({
    required this.collection,
    required this.requests,
    required this.globals,
    required this.environment,
    required this.environmentName,
    required this.data,
    this.fromOpenApi = false,
    this.specNotes = const [],
  });

  /// References of a multi-file OpenAPI document that were not followed,
  /// and why.
  final List<String> specNotes;

  final CollectionModel collection;

  /// The requests to run, in order: every request of the chosen folders.
  /// WebSocket, SSE and gRPC requests run their flows; Socket.IO and MQTT
  /// requests are reported as skipped.
  final List<RequestModel> requests;
  final List<KV> globals;

  /// Null when no environment was asked for (captures then go to the
  /// collection's variables, as in the app).
  final List<KV>? environment;
  final String? environmentName;
  final List<Map<String, String>> data;

  /// The collection was made from an OpenAPI or Swagger file, so its
  /// requests come from the spec's examples.
  final bool fromOpenApi;
}

/// Values of the variables marked secret, which reports and docs mask.
Set<String> secretValues(Iterable<List<KV>> lists) => {
  for (final list in lists)
    for (final v in list)
      if (v.secret) ...[
        if (v.value.isNotEmpty) v.value,
        if ((v.current ?? '').isNotEmpty) v.current!,
      ],
};

/// What `docs` documents: the collection, the environments whose variable
/// names are listed, and the secret values to mask.
class LoadedDocs {
  LoadedDocs({
    required this.collection,
    required this.environments,
    required this.secrets,
    this.specNotes = const [],
  });

  /// See [LoadedRun.specNotes].
  final List<String> specNotes;
  final CollectionModel collection;
  final List<EnvironmentModel> environments;
  final Set<String> secrets;
}

/// Reads the input of `docs`: a workspace export, a Postman collection, or
/// an OpenAPI or Swagger file. Throws [InputError] when it cannot.
Future<LoadedDocs> loadDocs(DocsOptions o) async {
  final main = await _importMain(o.file);
  final collection = _pickCollection(main.report, o.collection, o.file);
  final List<EnvironmentModel> envs;
  final envRef = o.environment;
  if (envRef != null) {
    envs = [_environment(envRef, main.report)];
  } else {
    envs = main.report.environments;
  }
  final globals = _globals(o.globals, main.report);
  final title = o.title?.trim() ?? '';
  if (title.isNotEmpty) collection.name = title;
  return LoadedDocs(
    collection: collection,
    environments: envs,
    secrets: secretValues([
      globals,
      collection.variables,
      for (final e in envs) e.variables,
    ]),
    specNotes: main.specNotes,
  );
}

/// What `mock` serves: the collection and the variables its paths and
/// examples resolve against.
class LoadedMock {
  LoadedMock({
    required this.collection,
    required this.vars,
    required this.fromOpenApi,
    this.specNotes = const [],
  });

  /// See [LoadedRun.specNotes].
  final List<String> specNotes;
  final CollectionModel collection;
  final Map<String, String> vars;
  final bool fromOpenApi;
}

/// Reads the input of `mock`. For an OpenAPI or Swagger file every response
/// gets an example, from the spec or sampled from its schema. Throws
/// [InputError] when a file cannot be read.
Future<LoadedMock> loadMock(MockOptions o) async {
  final loaded = await _importMain(o.file, sampleResponses: true);
  final main = loaded.report;
  final collection = _pickCollection(main, o.collection, o.file);
  final envRef = o.environment;
  final environment = envRef == null
      ? const <KV>[]
      : _environment(envRef, main).variables;
  return LoadedMock(
    collection: collection,
    vars: {
      ...kvMap(_globals(o.globals, main)),
      ...kvMap(collection.variables),
      ...kvMap(environment),
      ...o.envVars,
    },
    fromOpenApi: loaded.openApi,
    specNotes: loaded.specNotes,
  );
}

/// Reads [o]'s files. Throws [InputError] with a readable message for a
/// file that is missing or of the wrong kind.
Future<LoadedRun> loadRun(RunOptions o) async {
  final loaded = await _importMain(o.file);
  final main = loaded.report;
  // Whoever runs the command line chose this file, so its scripts run
  // (the app asks first for collections it imported).
  final collection = _pickCollection(main, o.collection, o.file)
    ..untrusted = false;
  for (final r in collection.requests) {
    r.untrustedScripts = false;
  }

  List<KV>? environment;
  String? environmentName;
  final envRef = o.environment;
  if (envRef != null) {
    final env = _environment(envRef, main);
    environment = [for (final v in env.variables) v.clone()];
    environmentName = env.name;
  }
  if (o.envVars.isNotEmpty) {
    environment ??= [];
    environmentName ??= 'Command line';
    _setAll(environment, o.envVars);
  }

  final globals = [for (final v in _globals(o.globals, main)) v.clone()];
  _setAll(globals, o.globalVars);

  final dataPath = o.iterationData;
  var data = const <Map<String, String>>[];
  if (dataPath != null) {
    try {
      data = readDataFile(
        decodeDataBytes(_readBytes(dataPath)),
        fileName: dataPath,
      ).rows;
    } on FormatException catch (e) {
      throw InputError('$dataPath: ${e.message}');
    }
  }

  final selected = _selectFolders(collection, collection.requests, o.folders);
  if (selected.isEmpty) {
    throw InputError(
      'Nothing to run: "${collection.name}" has no requests'
      '${o.folders.isEmpty ? '' : ' in ${o.folders.join(', ')}'}.',
    );
  }
  return LoadedRun(
    collection: collection,
    requests: selected,
    globals: globals,
    environment: environment,
    environmentName: environmentName,
    data: data,
    fromOpenApi: loaded.openApi,
    specNotes: loaded.specNotes,
  );
}

List<int> _readBytes(String path) {
  try {
    return File(path).readAsBytesSync();
  } on FileSystemException catch (e) {
    throw InputError('Cannot read $path: ${e.osError?.message ?? e.message}.');
  }
}

/// A file as imported, and whether it was an OpenAPI or Swagger document.
typedef _Imported = ({
  ImportReport report,
  bool openApi,
  List<String> specNotes,
});

/// The file a command was given. An OpenAPI document split across several
/// files has the files its references point to brought in (inside its own
/// folder tree, as in the app); references that were not followed come back
/// in `specNotes`. [sampleResponses]: see `importOpenApi`.
Future<_Imported> _importMain(
  String path, {
  bool sampleResponses = false,
}) async {
  try {
    final text = decodeDataBytes(_readBytes(path));
    if (_isOpenApi(text)) {
      final bundle = await loadOpenApiFromFile(path, text: text);
      return (
        report: importOpenApiDocument(
          bundle.document,
          sampleResponses: sampleResponses,
        ),
        openApi: true,
        specNotes: bundle.notes,
      );
    }
    // File paths stay: the run reads them only inside its working
    // directory.
    return (
      report: importApiFile(text, keepFilePaths: true),
      openApi: false,
      specNotes: const <String>[],
    );
  } on FormatException catch (e) {
    throw InputError('$path: ${e.message}');
  } on SpecFetchException catch (e) {
    throw InputError('$path: ${e.message}');
  }
}

/// An environment or globals file (never a multi-file document).
_Imported _import(String path) {
  try {
    final text = decodeDataBytes(_readBytes(path));
    if (_isOpenApi(text)) {
      return (
        report: importOpenApi(text),
        openApi: true,
        specNotes: const <String>[],
      );
    }
    return (
      report: importApiFile(text, keepFilePaths: true),
      openApi: false,
      specNotes: const <String>[],
    );
  } on FormatException catch (e) {
    throw InputError('$path: ${e.message}');
  }
}

CollectionModel _pickCollection(
  ImportReport report,
  String? want,
  String file,
) {
  final all = report.collections;
  if (all.isEmpty) {
    throw InputError(
      '$file has no collection to run (it holds '
      '${report.environments.isEmpty ? 'nothing runnable' : 'only environments'}).',
    );
  }
  if (want == null) {
    if (all.length == 1) return all.single;
    throw InputError(
      '$file has ${all.length} collections: '
      '${all.map((c) => '"${c.name}"').join(', ')}. '
      'Pick one with --collection <name>.',
    );
  }
  final lower = want.toLowerCase();
  final match =
      all.where((c) => c.id == want).firstOrNull ??
      all.where((c) => c.name == want).firstOrNull ??
      all.where((c) => c.name.toLowerCase() == lower).firstOrNull;
  if (match == null) {
    throw InputError(
      'No collection named "$want" in $file. It has: '
      '${all.map((c) => '"${c.name}"').join(', ')}.',
    );
  }
  return match;
}

EnvironmentModel _environment(String ref, ImportReport main) {
  if (File(ref).existsSync()) {
    final envs = _import(ref).report.environments;
    if (envs.isEmpty) throw InputError('$ref has no environment.');
    if (envs.length > 1) {
      throw InputError(
        '$ref has ${envs.length} environments '
        '(${envs.map((e) => '"${e.name}"').join(', ')}); '
        'use a file with one.',
      );
    }
    return envs.single;
  }
  final byName = main.environments.where((e) => e.name == ref).firstOrNull;
  if (byName != null) return byName;
  throw InputError(
    'Cannot find the environment "$ref": there is no such file'
    '${main.environments.isEmpty ? '' : ', and the run file has only '
              '${main.environments.map((e) => '"${e.name}"').join(', ')}'}.',
  );
}

List<KV> _globals(String? path, ImportReport main) {
  if (path == null) return const [];
  final report = _import(path).report;
  if (report.globals.isNotEmpty) return report.globals;
  final envs = report.environments;
  final named = envs.where((e) => e.name == 'Postman globals');
  if (named.length == 1) return named.single.variables;
  if (envs.length == 1) return envs.single.variables;
  throw InputError(
    envs.isEmpty
        ? '$path has no globals.'
        : '$path has ${envs.length} environments; use a Postman globals file.',
  );
}

/// Sets [values] as the variables' current values, adding missing ones.
void _setAll(List<KV> list, Map<String, String> values) {
  values.forEach((k, v) {
    final row = list.where((x) => x.key == k).firstOrNull;
    if (row != null) {
      row
        ..value = v
        ..current = null
        ..enabled = true;
    } else {
      list.add(KV(key: k, value: v));
    }
  });
}

List<RequestModel> _selectFolders(
  CollectionModel c,
  List<RequestModel> requests,
  List<String> folders,
) {
  if (folders.isEmpty) return requests;
  String clean(String f) => f.trim().replaceAll(RegExp(r'^/+|/+$'), '');
  final known = <String>{
    ...c.folders.keys,
    for (final r in c.requests) ...CollectionModel.folderChain(r.folder),
  };
  final wanted = [for (final f in folders) clean(f)];
  for (final f in wanted) {
    if (!known.contains(f)) {
      final list = known.toList()..sort();
      throw InputError(
        'No folder "$f" in "${c.name}". '
        '${list.isEmpty ? 'The collection has no folders.' : 'Folders: ${list.join(', ')}.'}',
      );
    }
  }
  return [
    for (final r in requests)
      if (wanted.any((f) => r.folder == f || r.folder.startsWith('$f/'))) r,
  ];
}

/// Whether [text] declares itself an OpenAPI 3 or Swagger 2 document, as
/// JSON or as YAML. Text that does not parse is left to the Postman import,
/// which words its error.
bool _isOpenApi(String text) {
  try {
    return looksLikeOpenApi(decodeJsonOrYaml(text));
  } on FormatException {
    // A spec with a YAML mistake deserves the parser's message.
    if (_declaresSpec.hasMatch(text)) rethrow;
    return false;
  }
}

final _declaresSpec = RegExp(
  r'''^\s*["']?(openapi|swagger)["']?\s*:''',
  multiLine: true,
);
