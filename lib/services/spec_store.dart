/// Where the app finds the OpenAPI document for "Matches the OpenAPI spec":
/// a copy of the spec a collection was imported or synced from, kept in the
/// data folder by its SHA-256, or a spec file the user chose for a
/// collection without one. Pure Dart; files go through [JsonStore], which
/// keeps them owner-only.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/models.dart';
import 'contract_check.dart';
import 'json_store.dart';
import 'openapi_contract.dart';
import 'openapi_fetch.dart';
import 'openapi_sync.dart';

class SpecStore {
  SpecStore(this._store);

  final JsonStore _store;

  /// Collection id → path of the spec file chosen for it. Kept on this
  /// device only: a path means nothing elsewhere, so it never goes into a
  /// collection or an export.
  static const filesDoc = 'openapi-spec-files.json';

  /// The data-folder file that holds the copy of the spec with [sha256].
  static String copyName(String sha256) => 'openapi-spec-$sha256.json';

  static final _sha = RegExp(r'^[0-9a-f]{64}$');

  final _copies = <String, OpenApiContract>{};
  final _chosen = <String, ({String stamp, OpenApiContract contract})>{};
  Map<String, String>? _files;

  /// Keeps the spec an import or sync read: [document] is the bundled,
  /// decoded document (`SpecBundle.document`) and [sha256] the hash the
  /// collection records (`OpenApiSource.sha256`). Old copies stay, so a
  /// collection restored from version history still finds its spec.
  Future<void> keep(String sha256, Object? document) async {
    if (!_sha.hasMatch(sha256) || document == null) return;
    try {
      await _store.writeJson(copyName(sha256), {'v': 1, 'document': document});
    } catch (_) {
      // A document JSON cannot hold (YAML's .inf, say) is simply not kept;
      // the check then asks for a spec file.
    }
  }

  /// The spec file chosen for the collection [collectionId], if any.
  Future<String?> chosenFile(String collectionId) async =>
      (await _loadFiles())[collectionId];

  /// Uses the spec file at [path] for the collection [collectionId] from
  /// now on; null forgets the choice.
  Future<void> chooseFile(String collectionId, String? path) async {
    final files = await _loadFiles();
    if (path == null) {
      if (files.remove(collectionId) == null) return;
    } else {
      files[collectionId] = path;
    }
    await _store.writeJson(filesDoc, Map.of(files));
  }

  Future<Map<String, String>> _loadFiles() async {
    final cached = _files;
    if (cached != null) return cached;
    final raw = await _store.readJson(filesDoc);
    return _files ??= {
      if (raw is Map)
        for (final e in raw.entries)
          if (e.key is String && e.value is String)
            e.key as String: e.value as String,
    };
  }

  /// The spec "Matches the OpenAPI spec" checks of [c]'s requests use:
  /// the copy of the spec it was imported or synced from, else the file
  /// chosen for it. Without either, a [ContractSpec.missing] that says
  /// what to do.
  Future<ContractSpec> forCollection(CollectionModel? c) async {
    if (c == null) {
      return const ContractSpec.missing(
        'This request is not saved in a collection, so it has no OpenAPI '
        'spec. Save it to a collection imported from a spec, or one with a '
        'spec file.',
      );
    }
    final source = OpenApiSource.of(c);
    final name = source == null
        ? ''
        : (source.fileName.isNotEmpty ? source.fileName : source.url);
    final sha = source?.sha256 ?? '';
    if (_sha.hasMatch(sha)) {
      final contract = await _copy(sha);
      if (contract != null) {
        return ContractSpec(
          contract,
          source: name.isEmpty ? 'the imported spec' : name,
        );
      }
    }
    final path = await chosenFile(c.id);
    if (path != null) return _fromFile(path);
    if (source != null) {
      return ContractSpec.missing(
        'The OpenAPI spec${name.isEmpty ? '' : ' $name'} this collection was '
        'imported from is not stored on this device. Sync the collection '
        'from its spec, or choose a spec file on the test.',
      );
    }
    return const ContractSpec.missing(
      'This collection was not imported from an OpenAPI spec. Choose a spec '
      'file on the test.',
    );
  }

  Future<OpenApiContract?> _copy(String sha) async {
    final hit = _copies[sha];
    if (hit != null) return hit;
    final raw = await _store.readJson(copyName(sha));
    if (raw is! Map) return null;
    try {
      return _copies[sha] = OpenApiContract(raw['document']);
    } on FormatException {
      return null;
    }
  }

  Future<ContractSpec> _fromFile(String path) async {
    final name = p.basename(path);
    final FileStat stat;
    try {
      stat = await FileStat.stat(path);
    } on FileSystemException {
      return _unreadable(name);
    }
    if (stat.type != FileSystemEntityType.file) return _unreadable(name);
    final stamp = '${stat.modified.millisecondsSinceEpoch}:${stat.size}';
    final hit = _chosen[path];
    if (hit != null && hit.stamp == stamp) {
      return ContractSpec(hit.contract, source: name, chosenFile: true);
    }
    try {
      final bundle = await loadOpenApiFromFile(path);
      final contract = OpenApiContract(bundle.document);
      _chosen[path] = (stamp: stamp, contract: contract);
      return ContractSpec(contract, source: name, chosenFile: true);
    } on SpecFetchException {
      return _unreadable(name);
    } on FormatException catch (e) {
      return ContractSpec.missing(
        'The spec file $name is not an OpenAPI document: ${e.message}',
      );
    }
  }

  static ContractSpec _unreadable(String name) => ContractSpec.missing(
    'The spec file $name chosen for this collection cannot be read any more. '
    'Choose it again on the test.',
  );
}
