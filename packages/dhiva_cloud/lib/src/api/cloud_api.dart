import '../errors.dart';
import 'models.dart';
import 'transport.dart';

/// The account-level API: who is signed in and what they can open.
///
/// Every method needs a session and throws [NotSignedInException] without
/// one, before anything is sent. Failures are the typed errors in
/// `errors.dart`: [NetworkException], [RateLimitedException],
/// [ForbiddenException] and the rest.
class CloudApi {
  /// Creates the API over [_transport]. Apps get one from `DhivaCloud.api`.
  CloudApi(this._transport);

  final Transport _transport;

  /// Any other API call, with the session's access token: for routes this
  /// package has no method for yet, such as hosted mocks. [path] starts
  /// with `/v1/`. Returns the decoded JSON body, or null for an empty one;
  /// errors are the same typed exceptions as every other method here.
  ///
  /// Signed out, it throws [NotSignedInException] without touching the
  /// network. After a `401` the token is refreshed and the request sent
  /// once more, which is safe because the server did not act on the first.
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
  }) async {
    if (!path.startsWith('/v1/')) {
      throw ArgumentError.value(path, 'path', 'must start with /v1/');
    }
    final response = await _transport.send(
      method.toUpperCase(),
      path,
      query: query,
      body: body,
    );
    return response.json;
  }

  /// The signed-in person, their organizations and their workspaces.
  Future<Me> me() async {
    final response = await _transport.send('GET', '/v1/me');
    return _parse(() => Me.fromJson(response.object));
  }

  /// Every workspace the person can open, by name.
  Future<List<Workspace>> workspaces() async {
    final response = await _transport.send('GET', '/v1/workspaces');
    return _parse(
      () => [for (final w in response.items) Workspace.fromJson(w)],
    );
  }

  /// The projects of [workspaceId] the person can see.
  Future<List<Project>> projects(
    String workspaceId, {
    bool includeArchived = false,
  }) async {
    final response = await _transport.send(
      'GET',
      '/v1/workspaces/${_segment(workspaceId)}/projects',
      query: {if (includeArchived) 'include_archived': 'true'},
    );
    return _parse(() => [for (final p in response.items) Project.fromJson(p)]);
  }

  /// Creates a project in [workspaceId].
  ///
  /// Needs the editor role and the `workspace:write` scope. The desktop
  /// apps' sign-ins do not carry that scope today, so from them this
  /// throws [InsufficientScopeException]; the dashboard is where projects
  /// are made.
  Future<Project> createProject(
    String workspaceId, {
    required String name,
    String description = '',
    bool restricted = false,
  }) async {
    final response = await _transport.send(
      'POST',
      '/v1/workspaces/${_segment(workspaceId)}/projects',
      body: {
        'name': name,
        'description': description,
        'restricted': restricted,
      },
    );
    return _parse(() => Project.fromJson(response.object));
  }
}

String _segment(String value) => Uri.encodeComponent(value);

/// Reads an answer, treating one in the wrong shape as a broken exchange
/// rather than letting a [TypeError] escape.
T _parse<T>(T Function() read) {
  try {
    return read();
  } on TypeError catch (e) {
    throw NetworkException('The server sent an unexpected answer.', cause: e);
  } on FormatException catch (e) {
    throw NetworkException('The server sent an unexpected answer.', cause: e);
  }
}
