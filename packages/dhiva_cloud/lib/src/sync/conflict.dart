import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'document.dart';
import 'sync_state_store.dart';

/// Why a document needs a decision.
enum ConflictReason {
  /// Edited here and on the server since the last sync.
  bothChanged,

  /// Never synced from this device, but the server already has a different
  /// document under the same kind and id.
  alreadyExists,

  /// Deleted on the server, edited here since the last sync.
  deletedOnServer,

  /// Deleted here, edited on the server since the last sync.
  deletedLocally,
}

/// A document that changed on both sides, handed to the app's
/// [ConflictResolver].
class SyncConflict {
  /// Creates the conflict.
  const SyncConflict({
    required this.reason,
    required this.local,
    required this.server,
    required this.lastSynced,
  });

  /// What happened on each side.
  final ConflictReason reason;

  /// The local document; null when it was deleted here.
  final LocalDoc? local;

  /// The server's document; [RemoteDoc.deleted] when it was deleted there.
  final RemoteDoc server;

  /// What was recorded at the last successful sync; null if never synced.
  final DocSyncRecord? lastSynced;

  /// The document both versions are of.
  DocKey get key => server.key;

  @override
  String toString() => 'SyncConflict($key, ${reason.name})';
}

/// What to do about a [SyncConflict].
enum ConflictResolution {
  /// Replace the local document with the server's (or remove it, if the
  /// server deleted it). The local edit is discarded.
  takeServer,

  /// Write the local document (or its deletion) again on top of the
  /// server's revision. The server's edit stays in its revision history.
  keepLocal,

  /// Keep both: the local document is copied under a new id (see
  /// [DuplicateDoc]) and uploaded as a new document; the server's version
  /// keeps the original id. When one side is a deletion there is only one
  /// version with content, and that one is kept under the original id.
  keepBoth,
}

/// Decides a conflict. May ask the person; sync waits for the answer.
typedef ConflictResolver =
    FutureOr<ConflictResolution> Function(SyncConflict conflict);

/// The default [ConflictResolver]: keep both versions, so nothing anyone
/// wrote is lost.
ConflictResolution keepBothResolver(SyncConflict conflict) =>
    ConflictResolution.keepBoth;

/// Returns a copy of [local] under the id [newId], for
/// [ConflictResolution.keepBoth]. The app adjusts anything inside the
/// content that names the id, and may retitle the copy ("… (conflict)").
///
/// [newId] is derived from the conflict itself, so if the app is closed
/// half-way through resolving and the conflict comes up again, the copy
/// lands on the same id instead of making a second one. Use it unless the
/// app's ids must follow another scheme. The copy must have the same kind
/// and a different id.
typedef DuplicateDoc =
    FutureOr<LocalDoc> Function(LocalDoc local, String newId);

/// The id suggested for the copy kept by [ConflictResolution.keepBoth]: a
/// UUID-shaped string derived from the document, the local content's hash
/// and the server's revision.
String conflictCopyId(DocKey key, String localHash, int serverRev) {
  final digest = sha256
      .convert(utf8.encode('conflict-copy\n$key\n$localHash\n$serverRev'))
      .toString();
  // Shaped like a version 4 UUID so apps that expect one accept it.
  final variant = '89ab'[int.parse(digest[16], radix: 16) & 3];
  return '${digest.substring(0, 8)}-${digest.substring(8, 12)}-'
      '4${digest.substring(13, 16)}-$variant${digest.substring(17, 20)}-'
      '${digest.substring(20, 32)}';
}
