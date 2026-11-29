/// The document kinds the server accepts, and which app writes each.
abstract final class DocKinds {
  /// One ApiWorkbench collection, credentials removed.
  static const awCollection = 'aw.collection';

  /// One ApiWorkbench environment; secret variables carry no value.
  static const awEnvironment = 'aw.environment';

  /// ApiWorkbench's global variables; the id is always `globals`.
  static const awGlobals = 'aw.globals';

  /// One Mock Studio project.
  static const msProject = 'ms.project';

  /// One BranchPilot repository: `{name, remote_url, default_branch}`.
  static const bpRepo = 'bp.repo';

  /// BranchPilot's branch and commit summary of one repository.
  static const bpInsight = 'bp.insight';

  /// Every kind the contract lists.
  static const all = {
    awCollection,
    awEnvironment,
    awGlobals,
    msProject,
    bpRepo,
    bpInsight,
  };
}

final _idPattern = RegExp(r'^[A-Za-z0-9._-]{1,128}$');

/// What identifies a document inside a workspace.
class DocKey implements Comparable<DocKey> {
  /// Creates a key.
  const DocKey(this.kind, this.id);

  /// Reads what [toString] wrote: `kind/id`.
  factory DocKey.parse(String text) {
    final slash = text.indexOf('/');
    if (slash <= 0) throw FormatException('Not a document key: $text');
    return DocKey(text.substring(0, slash), text.substring(slash + 1));
  }

  /// One of [DocKinds].
  final String kind;

  /// The app's own id for the thing.
  final String id;

  /// Whether [id] is 1–128 characters of `A–Z a–z 0–9 . _ -`, which is
  /// all the server accepts.
  bool get hasValidId => _idPattern.hasMatch(id);

  @override
  int compareTo(DocKey other) {
    final byKind = kind.compareTo(other.kind);
    return byKind != 0 ? byKind : id.compareTo(other.id);
  }

  @override
  bool operator ==(Object other) =>
      other is DocKey && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => '$kind/$id';
}

/// A document as the app holds it: what the app hands over to be synced,
/// and what the engine hands back when the server's version arrives.
class LocalDoc {
  /// Creates a document.
  const LocalDoc({
    required this.kind,
    required this.id,
    required this.content,
    this.title = '',
    this.projectId,
  });

  /// One of [DocKinds].
  final String kind;

  /// The app's own id for the thing.
  final String id;

  /// Shown in the dashboard's lists. Up to 200 characters; may be empty.
  final String title;

  /// The project it is filed under, or null.
  final String? projectId;

  /// The document itself, as plain JSON values. **The app strips secrets
  /// before handing it over**: the server cannot tell a credential from
  /// any other string, and neither can this package.
  final Map<String, Object?> content;

  /// The document's identity.
  DocKey get key => DocKey(kind, id);

  @override
  String toString() => 'LocalDoc($kind/$id)';
}

/// A document as the server holds it.
class RemoteDoc {
  /// Creates a document.
  const RemoteDoc({
    required this.kind,
    required this.id,
    required this.rev,
    required this.contentHash,
    required this.deleted,
    this.seq = 0,
    this.title = '',
    this.projectId,
    this.content,
    this.updatedAt,
    this.updatedByUserId,
    this.updatedByLabel = '',
  });

  /// Reads the server's JSON. Throws [FormatException] when the fields
  /// every document must have are missing.
  factory RemoteDoc.fromJson(Map<String, Object?> json) {
    final kind = json['kind'];
    final id = json['id'];
    final rev = json['rev'];
    if (kind is! String || id is! String || rev is! int) {
      throw const FormatException('Not a sync document.');
    }
    final content = json['content'];
    final updatedBy = json['updated_by'];
    final updatedAt = json['updated_at'];
    return RemoteDoc(
      kind: kind,
      id: id,
      rev: rev,
      seq: json['seq'] as int? ?? 0,
      title: json['title'] as String? ?? '',
      projectId: json['project_id'] as String?,
      content: content is Map<String, Object?> ? content : null,
      contentHash: json['content_hash'] as String? ?? '',
      deleted: json['deleted'] as bool? ?? false,
      updatedAt: updatedAt is String
          ? DateTime.tryParse(updatedAt)?.toUtc()
          : null,
      updatedByUserId: updatedBy is Map
          ? updatedBy['user_id'] as String?
          : null,
      updatedByLabel: updatedBy is Map
          ? updatedBy['label'] as String? ?? ''
          : '',
    );
  }

  /// One of [DocKinds].
  final String kind;

  /// The app's own id for the thing.
  final String id;

  /// Starts at 1 and goes up by one on every accepted write, deletion
  /// included.
  final int rev;

  /// Where this change sits in the workspace's change feed.
  final int seq;

  /// The title it was last written with.
  final String title;

  /// The project it is filed under, or null.
  final String? projectId;

  /// The document; null when the server left it out, empty for a
  /// tombstone.
  final Map<String, Object?>? content;

  /// The hash its last writer gave it.
  final String contentHash;

  /// Whether this is a tombstone: the document was deleted.
  final bool deleted;

  /// When it last changed.
  final DateTime? updatedAt;

  /// Who changed it last, when that was a person.
  final String? updatedByUserId;

  /// How the last writer appears in the audit log.
  final String updatedByLabel;

  /// The document's identity.
  DocKey get key => DocKey(kind, id);

  /// The same document in the shape the app's store takes.
  LocalDoc toLocal() => LocalDoc(
    kind: kind,
    id: id,
    title: title,
    projectId: projectId,
    content: content ?? const {},
  );

  @override
  String toString() =>
      'RemoteDoc($kind/$id rev $rev${deleted ? ', deleted' : ''})';
}
