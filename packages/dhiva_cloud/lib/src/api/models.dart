/// A person's account, as `GET /v1/me` describes it.
class User {
  /// Creates a user.
  const User({
    required this.id,
    required this.email,
    required this.name,
    this.emailVerified = false,
    this.createdAt,
  });

  /// Reads the server's JSON.
  factory User.fromJson(Map<String, Object?> json) => User(
    id: json['id'] as String,
    email: json['email'] as String,
    name: json['name'] as String? ?? '',
    emailVerified: json['email_verified'] as bool? ?? false,
    createdAt: _time(json['created_at']),
  );

  /// The account's UUID.
  final String id;

  /// The sign-in email address.
  final String email;

  /// The display name.
  final String name;

  /// Whether the address has been confirmed.
  final bool emailVerified;

  /// When the account was made.
  final DateTime? createdAt;

  /// The same shape [User.fromJson] reads.
  Map<String, Object?> toJson() => {
    'id': id,
    'email': email,
    'name': name,
    'email_verified': emailVerified,
    if (createdAt != null) 'created_at': createdAt!.toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      other is User &&
      other.id == id &&
      other.email == email &&
      other.name == name &&
      other.emailVerified == emailVerified;

  @override
  int get hashCode => Object.hash(id, email, name, emailVerified);

  @override
  String toString() => 'User($email)';
}

/// An organization the person belongs to.
class Organization {
  /// Creates an organization.
  const Organization({
    required this.id,
    required this.slug,
    required this.name,
    required this.role,
    required this.personal,
  });

  /// Reads the server's JSON.
  factory Organization.fromJson(Map<String, Object?> json) => Organization(
    id: json['id'] as String,
    slug: json['slug'] as String,
    name: json['name'] as String,
    role: json['role'] as String,
    personal: json['personal'] as bool? ?? false,
  );

  /// The organization's UUID.
  final String id;

  /// Its URL-safe short name.
  final String slug;

  /// Its display name.
  final String name;

  /// The person's role in it: `owner`, `admin` or `member`.
  final String role;

  /// Whether this is the organization made for the person at sign-up.
  final bool personal;

  @override
  String toString() => 'Organization($slug)';
}

/// A workspace the person can open.
class Workspace {
  /// Creates a workspace.
  const Workspace({
    required this.id,
    required this.orgId,
    required this.slug,
    required this.name,
    required this.role,
    this.createdAt,
  });

  /// Reads the server's JSON.
  factory Workspace.fromJson(Map<String, Object?> json) => Workspace(
    id: json['id'] as String,
    orgId: json['org_id'] as String,
    slug: json['slug'] as String,
    name: json['name'] as String,
    role: json['role'] as String? ?? 'viewer',
    createdAt: _time(json['created_at']),
  );

  /// The workspace's UUID; what every workspace route is keyed by.
  final String id;

  /// The organization it belongs to.
  final String orgId;

  /// Its URL-safe short name.
  final String slug;

  /// Its display name.
  final String name;

  /// The person's role in it: `admin`, `editor` or `viewer`.
  final String role;

  /// When it was made.
  final DateTime? createdAt;

  /// Whether the person's role lets them write documents here.
  bool get canWrite => role == 'admin' || role == 'editor';

  @override
  String toString() => 'Workspace($slug, $role)';
}

/// What `GET /v1/me` returns: the person and everything they can open.
class Me {
  /// Creates the answer.
  const Me({
    required this.user,
    required this.organizations,
    required this.workspaces,
  });

  /// Reads the server's JSON.
  factory Me.fromJson(Map<String, Object?> json) => Me(
    user: User.fromJson(_object(json['user'])),
    organizations: [
      for (final o in _list(json['orgs'])) Organization.fromJson(_object(o)),
    ],
    workspaces: [
      for (final w in _list(json['workspaces'])) Workspace.fromJson(_object(w)),
    ],
  );

  /// The signed-in person.
  final User user;

  /// Their organizations, the personal one first.
  final List<Organization> organizations;

  /// Every workspace they can open.
  final List<Workspace> workspaces;
}

/// A project: what a workspace's documents are filed under.
class Project {
  /// Creates a project.
  const Project({
    required this.id,
    required this.workspaceId,
    required this.slug,
    required this.name,
    required this.description,
    required this.restricted,
    required this.archived,
    this.createdAt,
    this.updatedAt,
  });

  /// Reads the server's JSON.
  factory Project.fromJson(Map<String, Object?> json) => Project(
    id: json['id'] as String,
    workspaceId: json['workspace_id'] as String,
    slug: json['slug'] as String,
    name: json['name'] as String,
    description: json['description'] as String? ?? '',
    restricted: json['restricted'] as bool? ?? false,
    archived: json['archived'] as bool? ?? false,
    createdAt: _time(json['created_at']),
    updatedAt: _time(json['updated_at']),
  );

  /// The project's UUID; what a document's `project_id` refers to.
  final String id;

  /// The workspace it is in.
  final String workspaceId;

  /// Its URL-safe short name.
  final String slug;

  /// Its display name.
  final String name;

  /// A longer description; may be empty.
  final String description;

  /// Whether only listed members and workspace admins can see it.
  final bool restricted;

  /// Whether it has been archived.
  final bool archived;

  /// When it was made.
  final DateTime? createdAt;

  /// When it last changed.
  final DateTime? updatedAt;

  @override
  String toString() => 'Project($slug)';
}

DateTime? _time(Object? value) =>
    value is String ? DateTime.tryParse(value)?.toUtc() : null;

Map<String, Object?> _object(Object? value) {
  if (value is Map<String, Object?>) return value;
  throw FormatException('Expected a JSON object, got ${value.runtimeType}.');
}

List<Object?> _list(Object? value) => value is List ? value : const [];
