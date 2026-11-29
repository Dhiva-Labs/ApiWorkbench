// Copied unchanged from developer-cloud: clients/dart/dhiva_cloud/test/support/fake_sync.dart
// (the dhiva_cloud package's in-process fake server). Keep it in step with
// that file rather than editing it here.

import 'dart:convert';
import 'dart:math';

/// Kinds the contract accepts.
const contractKinds = {
  'aw.collection',
  'aw.environment',
  'aw.globals',
  'ms.project',
  'bp.repo',
  'bp.insight',
};

final _idPattern = RegExp(r'^[A-Za-z0-9._-]{1,128}$');

class FakeDoc {
  FakeDoc(this.kind, this.id);

  final String kind;
  final String id;
  int rev = 0;
  int seq = 0;
  String title = '';
  String? projectId;
  Map<String, Object?> content = {};
  String contentHash = '';
  bool deleted = false;
  String updatedBy = '';

  Map<String, Object?> toJson({bool withContent = true}) => {
    'kind': kind,
    'id': id,
    'rev': rev,
    'seq': seq,
    'title': title,
    'project_id': projectId,
    if (withContent) 'content': _copy(content),
    'content_hash': contentHash,
    'deleted': deleted,
    'updated_at': '2026-11-29T05:00:00Z',
    'updated_by': {'user_id': null, 'label': updatedBy},
  };
}

Map<String, Object?> _copy(Map<String, Object?> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, Object?>;

class FakeEvent {
  FakeEvent(this.seq, this.kind, this.payload);

  final int seq;
  final String kind;
  final Map<String, Object?> payload;

  Map<String, Object?> toJson(String workspaceId) => {
    'seq': seq,
    'id': 'event-$seq',
    'workspace_id': workspaceId,
    'kind': kind,
    'payload': payload,
    'actor_user_id': null,
    'created_at': '2026-11-29T05:00:00Z',
  };
}

/// A reply from one of the routes: status and JSON body.
typedef SyncReply = (int, Map<String, Object?>);

/// One workspace's documents, following `docs/api/sync.md`: revisions,
/// the hash-first rule, conflicts carrying the current document,
/// tombstones, and a change feed in which each document appears once, in
/// its latest state, ordered by the position of its latest change.
class FakeWorkspace {
  FakeWorkspace(this.id);

  final String id;
  final docs = <String, FakeDoc>{};
  final events = <FakeEvent>[];
  int _seq = 0;

  /// `content` above this many bytes is refused with `413` (8 MiB on the
  /// real server; tests lower it).
  int contentLimit = 8 * 1024 * 1024;

  /// A change-feed page stops early past this much content (16 MiB on the
  /// real server; tests lower it).
  int pageBytes = 16 * 1024 * 1024;

  static int _depth(Object? value) => switch (value) {
    Map() => 1 + value.values.fold(0, (m, v) => max(m, _depth(v))),
    List() => 1 + value.fold(0, (m, v) => max(m, _depth(v))),
    _ => 0,
  };

  /// Called with every published event, for the WebSocket feed.
  void Function(FakeEvent event)? onEvent;

  static String _key(String kind, String id) => '$kind/$id';

  FakeDoc? doc(String kind, String id) => docs[_key(kind, id)];

  /// The live (not deleted) documents' content by `kind/id`.
  Map<String, Map<String, Object?>> get liveContent => {
    for (final doc in docs.values)
      if (!doc.deleted) '${doc.kind}/${doc.id}': doc.content,
  };

  SyncReply changes(Map<String, String> query) {
    final since = int.tryParse(query['since'] ?? '');
    if (query.containsKey('since') && since == null) {
      return _error(400, 'bad_request', 'Bad cursor.');
    }
    final kinds = query['kinds']?.split(',').toSet();
    if (kinds != null && !contractKinds.containsAll(kinds)) {
      return _field('kinds', 'Unknown kind.');
    }
    final limit = (int.tryParse(query['limit'] ?? '') ?? 200).clamp(1, 500);
    final withContent = query['content'] != 'false';
    final changed =
        docs.values
            .where((d) => d.seq > (since ?? 0))
            .where((d) => kinds == null || kinds.contains(d.kind))
            .toList()
          ..sort((a, b) => a.seq.compareTo(b.seq));
    // A page also stops early once its content passes [pageBytes], but
    // always holds at least one item.
    final page = <FakeDoc>[];
    var bytes = 0;
    for (final d in changed.take(limit)) {
      final size = withContent ? jsonEncode(d.content).length : 0;
      if (page.isNotEmpty && bytes + size > pageBytes) break;
      page.add(d);
      bytes += size;
    }
    final cursor = page.isNotEmpty ? page.last.seq : (since ?? _seq);
    return (
      200,
      {
        'items': [for (final d in page) d.toJson(withContent: withContent)],
        'cursor': '$cursor',
        'has_more': changed.length > page.length,
      },
    );
  }

  SyncReply get(String kind, String id) {
    final d = doc(kind, id);
    if (d == null) return _error(404, 'not_found', 'Not found.');
    return (200, d.toJson());
  }

  SyncReply put(String kind, String id, Object? body, String label) {
    if (!contractKinds.contains(kind)) {
      return _field('kind', 'Unknown kind.');
    }
    if (!_idPattern.hasMatch(id)) return _field('id', 'Bad id.');
    if (body is! Map<String, Object?>) {
      return _error(400, 'bad_request', 'Expected an object.');
    }
    final content = body['content'];
    final hash = body['content_hash'];
    final baseRev = body['base_rev'];
    final title = body['title'] as String? ?? '';
    if (content is! Map<String, Object?> || hash is! String || hash.isEmpty) {
      return _field('content', 'Required.');
    }
    if (baseRev != null && baseRev is! int) {
      return _field('base_rev', 'Must be an integer or null.');
    }
    if (title.runes.length > 200) return _field('title', 'Too long.');
    if (jsonEncode(content).length > contentLimit) {
      return _error(413, 'payload_too_large', 'Content over the limit.');
    }
    if (_depth(content) > 100) return _field('content', 'Nested too deep.');

    final current = doc(kind, id);
    // The hash check comes first: a retry is harmless.
    if (current != null && !current.deleted && current.contentHash == hash) {
      return (200, current.toJson());
    }
    if (current == null && baseRev == null) {
      final created = docs[_key(kind, id)] = FakeDoc(kind, id);
      _write(created, content, hash, title, body['project_id'], label);
      return (201, created.toJson());
    }
    if (current != null && baseRev == current.rev) {
      _write(current, content, hash, title, body['project_id'], label);
      return (200, current.toJson());
    }
    return _conflict(current);
  }

  SyncReply delete(String kind, String id, Map<String, String> query) {
    final current = doc(kind, id);
    if (current == null) return _error(404, 'not_found', 'Not found.');
    if (current.deleted) return (200, current.toJson());
    final baseRev = int.tryParse(query['base_rev'] ?? '');
    if (baseRev == null) return _error(400, 'bad_request', 'base_rev?');
    if (baseRev != current.rev) {
      return _conflict(current);
    }
    current
      ..rev += 1
      ..deleted = true
      ..content = {};
    _publish(current);
    return (200, current.toJson());
  }

  /// A write made by someone else, straight on the server.
  void serverWrite(String kind, String id, Map<String, Object?> content) {
    final d = docs.putIfAbsent(_key(kind, id), () => FakeDoc(kind, id));
    _write(
      d,
      content,
      'server-${d.rev + 1}-${content.hashCode}',
      '',
      null,
      'x',
    );
  }

  void _write(
    FakeDoc d,
    Map<String, Object?> content,
    String hash,
    String title,
    Object? projectId,
    String label,
  ) {
    d
      ..rev += 1
      ..content = _copy(content)
      ..contentHash = hash
      ..title = title
      ..projectId = projectId as String?
      ..deleted = false
      ..updatedBy = label;
    _publish(d);
  }

  void _publish(FakeDoc d) {
    d.seq = ++_seq;
    final event = FakeEvent(events.length + 1, 'sync.doc.changed', {
      'kind': d.kind,
      'id': d.id,
      'rev': d.rev,
      'seq': d.seq,
      'title': d.title,
      'project_id': d.projectId,
      'deleted': d.deleted,
    });
    events.add(event);
    onEvent?.call(event);
  }

  SyncReply eventsAfter(Map<String, String> query) {
    final after = int.tryParse(query['after'] ?? '');
    final items = after == null
        ? events.reversed.take(200).toList().reversed.toList()
        : events.where((e) => e.seq > after).take(1000).toList();
    final last = items.isNotEmpty
        ? items.last.seq
        : (after ?? (events.isEmpty ? 0 : events.last.seq));
    return (
      200,
      {
        'items': [for (final e in items) e.toJson(id)],
        'last_seq': last,
      },
    );
  }

  SyncReply _conflict(FakeDoc? current) => (
    409,
    {
      'error': {
        'code': 'conflict',
        'message':
            'This document changed on the server since you last synced it.',
        'details': {'current': current?.toJson()},
      },
    },
  );

  static SyncReply _field(String field, String message) => (
    422,
    {
      'error': {
        'code': 'validation_failed',
        'message': message,
        'details': {
          'fields': {field: message},
        },
      },
    },
  );

  static SyncReply _error(int status, String code, String message) => (
    status,
    {
      'error': {'code': code, 'message': message},
    },
  );
}
