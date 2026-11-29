import '../errors.dart';
import 'conflict.dart';
import 'document.dart';

/// A conflict met during a sync and what was done about it.
class ResolvedConflict {
  /// Creates the record.
  const ResolvedConflict({
    required this.key,
    required this.reason,
    required this.resolution,
    this.copy,
  });

  /// The document.
  final DocKey key;

  /// What happened on each side.
  final ConflictReason reason;

  /// What the resolver chose.
  final ConflictResolution resolution;

  /// The key of the local copy, when both versions were kept as two
  /// documents.
  final DocKey? copy;

  @override
  String toString() =>
      'ResolvedConflict($key, ${reason.name}, ${resolution.name})';
}

/// One document that could not be synced this time. The others went on;
/// the next sync tries this one again.
class DocSyncError {
  /// Creates the record.
  const DocSyncError(this.key, this.error);

  /// The document.
  final DocKey key;

  /// What went wrong: a [ValidationException] for content the server
  /// refused, a [NotFoundException] for a project the person cannot see,
  /// an [InvalidDocException] for something the engine would not send, a
  /// [DocumentRejectedException] for a server copy the app could not use.
  final DhivaCloudException error;

  @override
  String toString() => 'DocSyncError($key, $error)';
}

/// The engine refused a document before sending it: a kind this engine
/// does not sync, an id the server would refuse, or two documents with the
/// same key.
class InvalidDocException extends DhivaCloudException {
  /// Creates the error.
  const InvalidDocException(super.message);

  @override
  String toString() => 'InvalidDocException: $message';
}

/// Thrown by an app's `LocalDocStore.write` for a document it cannot use:
/// content another client or an older version shaped differently, say.
///
/// The engine records it in [SyncReport.errors] and carries on, and the
/// document is not written here until it changes on the server again. Any
/// other error from `write` (a full disk, a locked file) ends the sync so
/// it can be retried, because skipping it would lose the update.
class DocumentRejectedException extends DhivaCloudException {
  /// Creates the error with a [message] fit to show a person.
  const DocumentRejectedException(super.message);

  @override
  String toString() => 'DocumentRejectedException: $message';
}

/// What one `SyncEngine.sync()` did.
class SyncReport {
  /// Creates a report.
  const SyncReport({
    this.pulled = const [],
    this.pushed = const [],
    this.deletedLocally = const [],
    this.deletedOnServer = const [],
    this.conflicts = const [],
    this.errors = const [],
    this.failure,
  });

  /// Documents written to the app's store from the server.
  final List<DocKey> pulled;

  /// Documents written to the server from the app's store.
  final List<DocKey> pushed;

  /// Documents removed from the app's store because they were deleted on
  /// the server.
  final List<DocKey> deletedLocally;

  /// Documents deleted on the server because they were deleted here.
  final List<DocKey> deletedOnServer;

  /// Conflicts met, and how each was resolved.
  final List<ResolvedConflict> conflicts;

  /// Documents that could not be synced this time.
  final List<DocSyncError> errors;

  /// Why the sync stopped early, if it did. `sync()` throws this error; it
  /// is here for listeners of `SyncEngine.reports`.
  final DhivaCloudException? failure;

  /// Every document deleted on either side.
  List<DocKey> get deleted => [...deletedLocally, ...deletedOnServer];

  /// Whether nothing at all happened.
  bool get isEmpty =>
      pulled.isEmpty &&
      pushed.isEmpty &&
      deleted.isEmpty &&
      conflicts.isEmpty &&
      errors.isEmpty &&
      failure == null;

  @override
  String toString() =>
      'SyncReport(pulled ${pulled.length}, pushed ${pushed.length}, '
      'deleted ${deleted.length}, conflicts ${conflicts.length}, '
      'errors ${errors.length}${failure == null ? '' : ', failed: $failure'})';
}

/// Collects a [SyncReport] while a sync runs.
class SyncReportBuilder {
  /// See [SyncReport.pulled].
  final pulled = <DocKey>[];

  /// See [SyncReport.pushed].
  final pushed = <DocKey>[];

  /// See [SyncReport.deletedLocally].
  final deletedLocally = <DocKey>[];

  /// See [SyncReport.deletedOnServer].
  final deletedOnServer = <DocKey>[];

  /// See [SyncReport.conflicts].
  final conflicts = <ResolvedConflict>[];

  /// See [SyncReport.errors].
  final errors = <DocSyncError>[];

  /// The finished report.
  SyncReport build({DhivaCloudException? failure}) => SyncReport(
    pulled: List.unmodifiable(pulled),
    pushed: List.unmodifiable(pushed),
    deletedLocally: List.unmodifiable(deletedLocally),
    deletedOnServer: List.unmodifiable(deletedOnServer),
    conflicts: List.unmodifiable(conflicts),
    errors: List.unmodifiable(errors),
    failure: failure,
  );
}
