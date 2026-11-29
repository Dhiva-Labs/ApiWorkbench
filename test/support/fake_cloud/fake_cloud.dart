// Copied unchanged from developer-cloud: clients/dart/dhiva_cloud/test/support/fake_cloud.dart
// (the dhiva_cloud package's in-process fake server). Keep it in step with
// that file rather than editing it here.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'fake_auth.dart';
import 'fake_sync.dart';

export 'fake_auth.dart';
export 'fake_sync.dart';

/// What to do to a matching request instead of answering it normally.
enum FaultKind {
  /// Close the connection without applying anything.
  dropBeforeApply,

  /// Apply the request, then close the connection without answering: the
  /// client never learns that it worked.
  dropAfterApply,

  /// Answer `500` without applying anything.
  error500,

  /// Answer `429` without applying anything.
  rateLimited,

  /// Answer `503` with code `busy`, as for a document that keeps changing
  /// under the write.
  busy,

  /// Answer `403` with code `forbidden`, as for a document filed under a
  /// project the caller cannot edit.
  forbidden,

  /// Wait, then handle normally.
  delay,
}

class _Fault {
  _Fault(this.method, this.path, this.kind, this.remaining, this.delay);

  final String method;
  final String path;
  final FaultKind kind;
  int remaining;
  final Duration delay;
}

class _Reply {
  _Reply(this.status, this.body, [this.headers = const {}]);

  final int status;
  final Object? body;
  final Map<String, String> headers;
}

/// An in-process Dhiva Developer Cloud for tests: the token endpoint,
/// `/v1/me`, workspaces, projects, the sync routes and the event feed
/// (polling and WebSocket), with faults that can be injected per request.
class FakeCloud {
  FakeCloud._(this._server, this.clock) : auth = FakeAuth(clock);

  static Future<FakeCloud> start({FakeClock? clock}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final cloud = FakeCloud._(server, clock ?? FakeClock());
    server.listen(cloud._handle);
    return cloud;
  }

  final HttpServer _server;
  final FakeClock clock;
  final FakeAuth auth;
  final workspaces = <String, FakeWorkspace>{};
  final projects = <String, List<Map<String, Object?>>>{};
  final _faults = <_Fault>[];
  final _sockets = <String, Set<WebSocket>>{};

  /// Every request as `METHOD /path?query`, in arrival order.
  final requests = <String>[];

  /// When false, WebSocket upgrades are refused, as by a proxy.
  bool webSocketsEnabled = true;

  Uri get baseUrl => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> close() async {
    await dropFeeds();
    await _server.close(force: true);
  }

  FakeWorkspace workspace(String id) => workspaces.putIfAbsent(id, () {
    final ws = FakeWorkspace(id);
    ws.onEvent = (event) => _broadcast(id, event);
    return ws;
  });

  /// A person with one workspace (or the ones named).
  FakeUser addUser(String email, {List<String>? workspaceIds}) {
    final ids = workspaceIds ?? ['ws-${auth.users.length + 1}'];
    ids.forEach(workspace);
    return auth.addUser(email, ids);
  }

  /// Makes the next [times] requests whose method is [method] and whose
  /// path contains [path] go wrong in the way [kind] says.
  void inject(
    String method,
    String path,
    FaultKind kind, {
    int times = 1,
    Duration delay = Duration.zero,
  }) => _faults.add(_Fault(method, path, kind, times, delay));

  void clearFaults() => _faults.clear();

  /// Sends `{"type":"resync"}` on every open feed of [workspaceId].
  void resync(String workspaceId) {
    for (final socket in _sockets[workspaceId] ?? const <WebSocket>{}) {
      if (socket.closeCode != null) continue;
      socket.add(jsonEncode({'type': 'resync', 'last_seq': 0}));
    }
  }

  /// Closes every open feed, as a server restart would.
  Future<void> dropFeeds() async {
    for (final sockets in _sockets.values) {
      final open = sockets.toList();
      sockets.clear();
      for (final socket in open) {
        await socket.close();
      }
    }
  }

  int openFeeds(String workspaceId) => _sockets[workspaceId]?.length ?? 0;

  void _broadcast(String workspaceId, FakeEvent event) {
    for (final socket in _sockets[workspaceId] ?? const <WebSocket>{}) {
      if (socket.closeCode != null) continue;
      socket.add(
        jsonEncode({'type': 'event', 'event': event.toJson(workspaceId)}),
      );
    }
  }

  _Fault? _faultFor(HttpRequest request) {
    for (final fault in _faults) {
      if (fault.remaining > 0 &&
          fault.method == request.method &&
          request.uri.path.contains(fault.path)) {
        fault.remaining--;
        return fault;
      }
    }
    return null;
  }

  Future<void> _handle(HttpRequest request) async {
    requests.add('${request.method} ${request.uri}');
    try {
      final fault = _faultFor(request);
      if (fault?.kind == FaultKind.delay) {
        await Future<void>.delayed(fault!.delay);
      }
      if (fault?.kind == FaultKind.dropBeforeApply) return await _drop(request);
      if (fault?.kind == FaultKind.error500) {
        return await _send(request, _Reply(500, _err('internal', 'Boom.')));
      }
      if (fault?.kind == FaultKind.forbidden) {
        return await _send(request, _Reply(403, _err('forbidden', 'No.')));
      }
      if (fault?.kind == FaultKind.busy) {
        return await _send(request, _Reply(503, _err('busy', 'Try again.')));
      }
      if (fault?.kind == FaultKind.rateLimited) {
        return await _send(
          request,
          _Reply(429, _err('rate_limited', 'Slow down.'), {'retry-after': '7'}),
        );
      }
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        return await _upgrade(request);
      }
      final reply = await _route(request);
      if (fault?.kind == FaultKind.dropAfterApply) return await _drop(request);
      await _send(request, reply);
    } catch (e, stack) {
      stderr.writeln('fake cloud failed: $e\n$stack');
      try {
        await _send(request, _Reply(500, _err('internal', '$e')));
      } catch (_) {}
    }
  }

  Future<void> _drop(HttpRequest request) async {
    final socket = await request.response.detachSocket(writeHeaders: false);
    socket.destroy();
  }

  Future<void> _send(HttpRequest request, _Reply reply) async {
    final response = request.response..statusCode = reply.status;
    reply.headers.forEach(response.headers.set);
    if (reply.body != null) {
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(reply.body));
    }
    await response.close();
  }

  static Map<String, Object?> _err(String code, String message) => {
    'error': {'code': code, 'message': message},
  };

  FakeGrant? _bearer(HttpRequest request) {
    final header = request.headers.value('authorization') ?? '';
    if (!header.startsWith('Bearer ')) return null;
    return auth.grantForAccess(header.substring(7));
  }

  Future<_Reply> _route(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    final text = await utf8.decodeStream(request);

    if (path == '/oauth/token' && method == 'POST') {
      final (status, body) = auth.token(Uri.splitQueryString(text));
      return _Reply(status, body, {'cache-control': 'no-store'});
    }
    if (path == '/oauth/revoke' && method == 'POST') {
      auth.revoke(Uri.splitQueryString(text)['token'] ?? '');
      return _Reply(200, null);
    }

    final grant = _bearer(request);
    if (grant == null) {
      return _Reply(401, _err('unauthenticated', 'Sign in to continue.'));
    }
    final user = grant.user;
    Object? json() => text.isEmpty ? null : jsonDecode(text);
    _Reply? scope(String needed) => grant.scopes.contains(needed)
        ? null
        : _Reply(403, {
            'error': {
              'code': 'insufficient_scope',
              'message': 'This token does not have the $needed scope.',
              'details': {'scope': needed},
            },
          });

    if (path == '/v1/me' && method == 'GET') {
      return scope('account:read') ??
          _Reply(200, {
            'user': {
              'id': user.id,
              'email': user.email,
              'name': 'Test Person',
              'email_verified': true,
              'created_at': '2026-11-29T05:00:00Z',
            },
            'orgs': [
              {
                'id': 'org-${user.id}',
                'slug': 'personal',
                'name': 'Personal',
                'role': 'owner',
                'personal': true,
              },
            ],
            'workspaces': [for (final ws in user.workspaceIds) _workspace(ws)],
          });
    }
    if (path == '/v1/workspaces' && method == 'GET') {
      return scope('workspace:read') ??
          _Reply(200, {
            'items': [for (final ws in user.workspaceIds) _workspace(ws)],
            'next_cursor': null,
          });
    }

    final parts = path.split('/');
    // ['', 'v1', 'workspaces', ws, ...rest]
    if (parts.length < 5 || parts[1] != 'v1' || parts[2] != 'workspaces') {
      return _Reply(404, _err('not_found', 'Not found.'));
    }
    final wsId = Uri.decodeComponent(parts[3]);
    if (!user.workspaceIds.contains(wsId)) {
      return _Reply(404, _err('not_found', 'Not found.'));
    }
    final ws = workspace(wsId);
    final rest = parts.sublist(4);
    final query = request.uri.queryParameters;
    SyncReply? result;

    if (rest case ['projects']) {
      if (method == 'GET') {
        return scope('workspace:read') ??
            _Reply(200, {'items': projects[wsId] ?? [], 'next_cursor': null});
      }
      if (method == 'POST') {
        final denied = scope('workspace:write');
        if (denied != null) return denied;
        final body = json() as Map<String, Object?>;
        final name = (body['name'] as String? ?? '').trim();
        if (name.isEmpty) {
          return _Reply(422, {
            'error': {
              'code': 'validation_failed',
              'message': 'Required.',
              'details': {
                'fields': {'name': 'Required.'},
              },
            },
          });
        }
        final list = projects.putIfAbsent(wsId, () => []);
        final project = {
          'id': 'project-${list.length + 1}',
          'workspace_id': wsId,
          'slug': name.toLowerCase().replaceAll(' ', '-'),
          'name': name,
          'description': body['description'] ?? '',
          'restricted': body['restricted'] ?? false,
          'archived': false,
          'created_at': '2026-11-29T05:00:00Z',
          'updated_at': '2026-11-29T05:00:00Z',
        };
        list.add(project);
        return _Reply(201, project);
      }
    }
    if (rest case ['events'] when method == 'GET') {
      final denied = scope('workspace:read');
      if (denied != null) return denied;
      result = ws.eventsAfter(query);
    }
    if (rest case ['sync', 'changes'] when method == 'GET') {
      final denied = scope('sync:read');
      if (denied != null) return denied;
      result = ws.changes(query);
    }
    if (rest case ['docs', final kindPart, final idPart]) {
      final kind = Uri.decodeComponent(kindPart);
      final id = Uri.decodeComponent(idPart);
      final denied = scope(method == 'GET' ? 'sync:read' : 'sync:write');
      if (denied != null) return denied;
      result = switch (method) {
        'GET' => ws.get(kind, id),
        'PUT' => ws.put(kind, id, json(), user.email),
        'DELETE' => ws.delete(kind, id, query),
        _ => null,
      };
    }
    if (result == null) return _Reply(404, _err('not_found', 'Not found.'));
    return _Reply(result.$1, result.$2);
  }

  Map<String, Object?> _workspace(String id) => {
    'id': id,
    'org_id': 'org-1',
    'slug': id,
    'name': 'Workspace $id',
    'role': 'editor',
    'created_at': '2026-11-29T05:00:00Z',
  };

  Future<void> _upgrade(HttpRequest request) async {
    final grant = _bearer(request);
    final parts = request.uri.path.split('/');
    final ok =
        webSocketsEnabled &&
        grant != null &&
        parts.length == 6 &&
        parts[5] == 'stream' &&
        grant.user.workspaceIds.contains(parts[3]);
    if (!ok) {
      request.response.statusCode = grant == null ? 401 : 400;
      await request.response.close();
      return;
    }
    final wsId = parts[3];
    final socket = await WebSocketTransformer.upgrade(request);
    final open = _sockets.putIfAbsent(wsId, () => {})..add(socket);
    final events = workspace(wsId).events;
    socket.add(
      jsonEncode({
        'type': 'hello',
        'last_seq': events.isEmpty ? 0 : events.last.seq,
      }),
    );
    socket.listen(
      (_) {},
      onDone: () => open.remove(socket),
      onError: (Object _) => open.remove(socket),
    );
  }
}
