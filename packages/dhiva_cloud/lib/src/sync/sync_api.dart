import '../api/transport.dart';
import '../errors.dart';
import 'document.dart';

/// One page of the change feed (`GET /sync/changes`).
class ChangesPage {
  /// Creates a page.
  const ChangesPage({
    required this.items,
    required this.cursor,
    required this.hasMore,
  });

  /// Documents changed after the cursor sent, oldest change first, each in
  /// its latest state.
  final List<RemoteDoc> items;

  /// What to send as `since` next time. Opaque.
  final String cursor;

  /// Whether to call again straight away.
  final bool hasMore;
}

/// The server's answer to a write.
class WriteResult {
  /// Creates the result.
  const WriteResult(this.status, this.doc);

  /// `201` for a new document, `200` otherwise.
  final int status;

  /// The document as the server now holds it.
  final RemoteDoc doc;
}

/// A write was refused with `409` because the document changed on the
/// server. [current] is the server's copy, with content.
class DocConflictException extends ConflictException {
  /// Creates the error.
  DocConflictException(ConflictException source, this.current)
    : super(
        code: source.code,
        message: source.message,
        details: source.details,
      );

  /// The document as the server holds it now.
  final RemoteDoc current;
}

/// The routes of `docs/api/sync.md` that the sync engine uses.
///
/// Requests go through [Transport], so a signed-out call fails with
/// [NotSignedInException] before anything is sent.
class SyncApi {
  /// Creates the API over [_transport].
  SyncApi(this._transport);

  final Transport _transport;

  static String _ws(String workspaceId) =>
      '/v1/workspaces/${Uri.encodeComponent(workspaceId)}';

  static String _doc(String workspaceId, DocKey key) =>
      '${_ws(workspaceId)}/docs/${Uri.encodeComponent(key.kind)}/'
      '${Uri.encodeComponent(key.id)}';

  /// The change feed after [since] (everything when null), limited to
  /// [kinds] when given.
  Future<ChangesPage> changes(
    String workspaceId, {
    String? since,
    Set<String>? kinds,
    int? limit,
  }) async {
    final response = await _transport.send(
      'GET',
      '${_ws(workspaceId)}/sync/changes',
      query: {
        'since': ?since,
        if (kinds != null && kinds.isNotEmpty)
          'kinds': (kinds.toList()..sort()).join(','),
        if (limit != null) 'limit': '$limit',
      },
    );
    final body = response.object;
    final cursor = body['cursor'];
    final hasMore = body['has_more'];
    if (cursor is! String || hasMore is! bool) {
      throw const NetworkException('The server sent an unexpected answer.');
    }
    return ChangesPage(
      items: [for (final item in response.items) _remote(item)],
      cursor: cursor,
      hasMore: hasMore,
    );
  }

  /// One document with content.
  Future<RemoteDoc> get(String workspaceId, DocKey key) async {
    final response = await _transport.send('GET', _doc(workspaceId, key));
    return _remote(response.object);
  }

  /// `PUT /docs/{kind}/{id}`. Throws [DocConflictException] on `409`, and
  /// [NotFoundException] when a `409` says the server never had the
  /// document (`details.current: null`).
  Future<WriteResult> put(
    String workspaceId,
    LocalDoc doc, {
    required int? baseRev,
    required String contentHash,
  }) async {
    try {
      final response = await _transport.send(
        'PUT',
        _doc(workspaceId, doc.key),
        body: {
          'base_rev': baseRev,
          'content': doc.content,
          'content_hash': contentHash,
          'title': doc.title,
          'project_id': doc.projectId,
        },
      );
      return WriteResult(response.status, _remote(response.object));
    } on ConflictException catch (e) {
      throw await _conflict(workspaceId, doc.key, e);
    }
  }

  /// `DELETE /docs/{kind}/{id}?base_rev=N`. Throws [DocConflictException]
  /// on `409`.
  Future<WriteResult> delete(
    String workspaceId,
    DocKey key, {
    required int baseRev,
  }) async {
    try {
      final response = await _transport.send(
        'DELETE',
        _doc(workspaceId, key),
        query: {'base_rev': '$baseRev'},
      );
      return WriteResult(response.status, _remote(response.object));
    } on ConflictException catch (e) {
      throw await _conflict(workspaceId, key, e);
    }
  }

  /// The conflict with the server's copy attached: from the body when it
  /// carries one, else fetched. `details.current: null` means the server
  /// has no such document at all, which is a [NotFoundException] here.
  Future<ApiException> _conflict(
    String workspaceId,
    DocKey key,
    ConflictException e,
  ) async {
    final current = e.details['current'];
    if (e.details.containsKey('current') && current == null) {
      return NotFoundException(
        code: 'not_found',
        message: 'The server has no such document.',
        details: e.details,
      );
    }
    if (current is Map<String, Object?>) {
      try {
        return DocConflictException(e, RemoteDoc.fromJson(current));
      } on FormatException {
        // Fall back to reading it.
      }
    }
    return DocConflictException(e, await get(workspaceId, key));
  }

  static RemoteDoc _remote(Map<String, Object?> json) {
    try {
      return RemoteDoc.fromJson(json);
    } on FormatException catch (e) {
      throw NetworkException(
        'The server sent an unexpected document.',
        cause: e,
      );
    } on TypeError catch (e) {
      throw NetworkException(
        'The server sent an unexpected document.',
        cause: e,
      );
    }
  }
}
