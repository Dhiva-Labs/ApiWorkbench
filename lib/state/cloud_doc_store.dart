import 'dart:async';

import 'package:dhiva_cloud/dhiva_cloud.dart';

import '../models/models.dart';
import '../services/cloud/cloud_content.dart';
import '../services/cloud/cloud_settings.dart';
import 'app_state.dart';

/// The document kinds ApiWorkbench syncs.
const awDocKinds = {
  DocKinds.awCollection,
  DocKinds.awEnvironment,
  DocKinds.awGlobals,
};

/// ApiWorkbench's collections, environments and globals as Dhiva Cloud
/// documents: the sync engine's only view of the app's data.
///
/// [list] hands over only what the person turned on in [settings], in the
/// secret-free form of `cloud_content.dart`. Documents from the cloud go
/// through [AppState]'s normal save path, keeping this device's
/// credentials, secret values and current values.
class CloudDocStore extends LocalDocStore {
  CloudDocStore({
    required this.app,
    required this.settings,
    required this.saveSettings,
    this.onStored,
  });

  final AppState app;
  final CloudSettings settings;

  /// Writes [settings] to disk after a document from the cloud selected or
  /// deselected something.
  final Future<void> Function() saveSettings;

  /// Told what this store now holds for a key (null: nothing) after the
  /// engine wrote or removed it, so that is not mistaken for a local edit.
  final void Function(DocKey key, LocalDoc? doc)? onStored;

  /// Conflict copies made by [duplicate] and not yet written, by copy id:
  /// the item they copy, whose credentials the copy takes.
  final _copyOf = <String, String>{};

  static LocalDoc collectionDoc(CollectionModel c) => LocalDoc(
    kind: DocKinds.awCollection,
    id: c.id,
    title: c.name,
    content: collectionForCloud(c),
  );

  static LocalDoc environmentDoc(EnvironmentModel e) => LocalDoc(
    kind: DocKinds.awEnvironment,
    id: e.id,
    title: e.name,
    content: environmentForCloud(e),
  );

  static LocalDoc globalsDoc(List<KV> globals) => LocalDoc(
    kind: DocKinds.awGlobals,
    id: 'globals',
    title: 'Globals',
    content: globalsForCloud(globals),
  );

  EnvironmentModel? _environment(String id) {
    for (final e in app.environments) {
      if (e.id == id) return e;
    }
    return null;
  }

  @override
  Future<List<LocalDoc>> list() async => [
    for (final c in app.collections)
      if (settings.collections.contains(c.id)) collectionDoc(c),
    for (final e in app.environments)
      if (settings.environments.contains(e.id)) environmentDoc(e),
    if (settings.globals) globalsDoc(app.globals),
  ];

  @override
  Future<LocalDoc?> read(DocKey key) async {
    switch (key.kind) {
      case DocKinds.awCollection:
        final c = app.collectionById(key.id);
        return c != null && settings.collections.contains(c.id)
            ? collectionDoc(c)
            : null;
      case DocKinds.awEnvironment:
        final e = _environment(key.id);
        return e != null && settings.environments.contains(e.id)
            ? environmentDoc(e)
            : null;
      case DocKinds.awGlobals:
        return settings.globals ? globalsDoc(app.globals) : null;
    }
    return null;
  }

  @override
  Future<LocalDoc> write(LocalDoc doc) async {
    final key = doc.key.toString();
    final LocalDoc stored;
    switch (doc.kind) {
      case DocKinds.awCollection:
        final existing = app.collectionById(doc.id);
        final origin = _copyOf.remove(doc.id);
        final source = origin == null ? null : app.collectionById(origin);
        final c = _readable(
          doc,
          () => collectionFromCloud(
            doc.id,
            doc.content,
            local:
                existing ??
                (source == null ? null : collectionAsCopy(source, doc.id)),
          ),
        );
        app.putCollection(c);
        settings.collections.add(c.id);
        stored = collectionDoc(c);
      case DocKinds.awEnvironment:
        final existing = _environment(doc.id);
        final origin = _copyOf.remove(doc.id);
        final source = origin == null ? null : _environment(origin);
        final e = _readable(
          doc,
          () => environmentFromCloud(
            doc.id,
            doc.content,
            local:
                existing ??
                (source == null
                    ? null
                    : EnvironmentModel.fromJson(source.toJson())),
          ),
        );
        app.putEnvironment(e);
        settings.environments.add(e.id);
        stored = environmentDoc(e);
      case DocKinds.awGlobals:
        final g = _readable(
          doc,
          () => globalsFromCloud(doc.content, local: app.globals),
        );
        app.replaceGlobals(g);
        settings.globals = true;
        stored = globalsDoc(g);
      default:
        throw ArgumentError.value(doc.kind, 'kind', 'Not an ApiWorkbench kind');
    }
    settings.stopped.remove(key);
    settings.deleted.remove(key);
    await saveSettings();
    onStored?.call(doc.key, stored);
    return stored;
  }

  /// [parse] of a document from the cloud, or [DocumentRejectedException]
  /// when its content is not in a shape this app reads: the sync reports
  /// it and goes on, and this device's copy is left as it was.
  static T _readable<T>(LocalDoc doc, T Function() parse) {
    try {
      return parse();
    } on TypeError catch (e) {
      throw _rejected(doc, e);
    } on FormatException catch (e) {
      throw _rejected(doc, e);
    } on ArgumentError catch (e) {
      throw _rejected(doc, e);
    }
  }

  static DocumentRejectedException _rejected(LocalDoc doc, Object e) =>
      DocumentRejectedException(
        '"${doc.title.isEmpty ? doc.id : doc.title}" from Dhiva Cloud '
        'could not be read by this version of ApiWorkbench ($e).',
      );

  /// Removes an item deleted in the cloud, only if it syncs here. The
  /// globals are never cleared: a deletion in the cloud turns their sync
  /// off and leaves the values on this device.
  @override
  Future<void> remove(DocKey key) async {
    switch (key.kind) {
      case DocKinds.awCollection:
        // Deselect first, so the app does not report it as deleted here.
        if (!settings.collections.remove(key.id)) return;
        await saveSettings();
        final c = app.collectionById(key.id);
        if (c != null) app.deleteCollection(c);
      case DocKinds.awEnvironment:
        if (!settings.environments.remove(key.id)) return;
        await saveSettings();
        final e = _environment(key.id);
        if (e != null) app.deleteEnvironment(e);
      case DocKinds.awGlobals:
        if (!settings.globals) return;
        settings.globals = false;
        await saveSettings();
    }
    onStored?.call(key, null);
  }

  @override
  Future<bool> exists(DocKey key) async {
    if (key.kind == DocKinds.awGlobals) return true;
    final k = key.toString();
    // Deleted here by the person: the deletion goes to the cloud.
    if (settings.deleted.contains(k)) return false;
    // Turned off: what the cloud does with it stays out of this device.
    if (settings.stopped.contains(k)) return true;
    final here = switch (key.kind) {
      // A synced item that is missing without having been deleted (a file
      // that could not be read) counts as present, so it is never deleted
      // in the cloud on that account.
      DocKinds.awCollection =>
        app.collectionById(key.id) != null ||
            settings.collections.contains(key.id),
      DocKinds.awEnvironment =>
        _environment(key.id) != null || settings.environments.contains(key.id),
      _ => false,
    };
    // Unless the person asked for items from other devices, one this
    // device has never had is passed over as if it were here, unsynced.
    return here || !settings.receive;
  }

  /// The copy kept when a collection or environment changed both here and
  /// in the cloud: named "… (conflict)", under the id the engine suggests.
  LocalDoc duplicate(LocalDoc local, String newId) {
    switch (local.kind) {
      case DocKinds.awCollection:
        _copyOf[newId] = local.id;
        final content = collectionCopyContent(local.content, newId);
        return LocalDoc(
          kind: local.kind,
          id: newId,
          title: conflictCopyName(local.title),
          content: content,
        );
      case DocKinds.awEnvironment:
        _copyOf[newId] = local.id;
        return LocalDoc(
          kind: local.kind,
          id: newId,
          title: conflictCopyName(local.title),
          content: {
            ...local.content,
            'id': newId,
            'name': conflictCopyName(local.content['name']),
          },
        );
    }
    throw StateError('The globals are merged, never copied.');
  }

  /// Keeps both versions of a collection or environment. The globals, of
  /// which there is one, are merged instead: every name from either side,
  /// this device's variable where both have it, uploaded as this device's
  /// version.
  FutureOr<ConflictResolution> resolve(SyncConflict conflict) {
    if (conflict.key.kind != DocKinds.awGlobals) {
      return ConflictResolution.keepBoth;
    }
    final local = conflict.local;
    final theirs = conflict.server.content;
    if (local != null && !conflict.server.deleted && theirs != null) {
      final merged = globalsFromCloud(
        mergeGlobalsContent(local.content, theirs),
        local: app.globals,
      );
      app.replaceGlobals(merged);
      // keepLocal uploads conflict.local, hashed once this returns; it is
      // this store's own map, so it can carry the merged list. Should it
      // not, the next sync uploads the merged globals instead.
      try {
        local.content['variables'] = globalsForCloud(merged)['variables'];
      } on UnsupportedError {
        // Read-only content: see above.
      }
    }
    return ConflictResolution.keepLocal;
  }
}
