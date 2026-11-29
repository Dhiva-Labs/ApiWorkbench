import '../json_store.dart';

/// Where Dhiva Cloud is unless the person enters a self-hosted address.
const defaultCloudServer = 'https://cloud.dhivalabs.com';

/// The Dhiva Cloud choices, kept in `cloud.json` in the data folder. No
/// secret and no content: the server address, whether a sign-in left a
/// session in the keychain, the workspace, and which items sync.
///
/// Every item starts off: a collection, an environment or the globals sync
/// only once the person turns them on (or they arrive from the cloud).
class CloudSettings {
  CloudSettings({
    this.server = defaultCloudServer,
    this.signedIn = false,
    this.accountId,
    this.workspaceId,
    this.workspaceName,
    Set<String>? collections,
    Set<String>? environments,
    this.globals = false,
    this.receive = false,
    Set<String>? deleted,
    Set<String>? stopped,
    Set<String>? rescan,
  }) : collections = collections ?? {},
       environments = environments ?? {},
       deleted = deleted ?? {},
       stopped = stopped ?? {},
       rescan = rescan ?? {};

  static const fileName = 'cloud.json';

  /// The server address, without a trailing slash.
  String server;

  /// A sign-in left a session in the keychain. Only then does start-up
  /// read it; a fresh install reads nothing and builds no cloud client.
  bool signedIn;

  /// Who signed in last, so another account starts with nothing on.
  String? accountId;

  String? workspaceId;
  String? workspaceName;

  /// Ids of the collections and environments that sync.
  final Set<String> collections;
  final Set<String> environments;

  /// Whether the globals sync.
  bool globals;

  /// Whether collections and environments that other devices sync to the
  /// workspace come to this device (and then sync like the others).
  bool receive;

  /// Keys (`kind/id`) of synced items the person deleted on this device,
  /// until the deletion has synced. Only these are deleted in the cloud;
  /// an item that merely went missing (a file that could not be read) is
  /// left alone there.
  final Set<String> deleted;

  /// Keys of items the person turned off, so later changes in the cloud
  /// stay out of this device.
  final Set<String> stopped;

  /// Workspaces whose change feed is read from the start at the next sync,
  /// so items passed over while [receive] was off come in.
  final Set<String> rescan;

  /// Whether anything at all is turned on.
  bool get hasSelection =>
      collections.isNotEmpty || environments.isNotEmpty || globals || receive;

  /// Forgets the account, the workspace and every choice; keeps [server].
  void reset() {
    signedIn = false;
    accountId = null;
    workspaceId = null;
    workspaceName = null;
    collections.clear();
    environments.clear();
    globals = false;
    receive = false;
    deleted.clear();
    stopped.clear();
    rescan.clear();
  }

  Map<String, dynamic> toJson() => {
    'v': 1,
    'server': server,
    if (signedIn) 'signedIn': true,
    'accountId': ?accountId,
    'workspaceId': ?workspaceId,
    'workspaceName': ?workspaceName,
    if (collections.isNotEmpty) 'collections': collections.toList()..sort(),
    if (environments.isNotEmpty) 'environments': environments.toList()..sort(),
    if (globals) 'globals': true,
    if (receive) 'receive': true,
    if (deleted.isNotEmpty) 'deleted': deleted.toList()..sort(),
    if (stopped.isNotEmpty) 'stopped': stopped.toList()..sort(),
    if (rescan.isNotEmpty) 'rescan': rescan.toList()..sort(),
  };

  factory CloudSettings.fromJson(Map<dynamic, dynamic> j) {
    Set<String> ids(Object? v) =>
        v is List ? {...v.whereType<String>()} : <String>{};
    String? text(Object? v) => v is String && v.isNotEmpty ? v : null;
    return CloudSettings(
      server: text(j['server']) ?? defaultCloudServer,
      signedIn: j['signedIn'] == true,
      accountId: text(j['accountId']),
      workspaceId: text(j['workspaceId']),
      workspaceName: text(j['workspaceName']),
      collections: ids(j['collections']),
      environments: ids(j['environments']),
      globals: j['globals'] == true,
      receive: j['receive'] == true,
      deleted: ids(j['deleted']),
      stopped: ids(j['stopped']),
      rescan: ids(j['rescan']),
    );
  }

  /// Reads [fileName]; defaults when it is missing or unreadable.
  static Future<CloudSettings> load(JsonStore files) async {
    final raw = await files.readJson(fileName);
    return raw is Map ? CloudSettings.fromJson(raw) : CloudSettings();
  }

  Future<void> save(JsonStore files) => files.writeJson(fileName, toJson());
}

/// [text] as a server address the cloud client accepts, or why not.
///
/// `https` is required; plain `http` only for this computer (a server run
/// for testing). A missing scheme means `https`.
({Uri? url, String? error}) parseCloudServer(String text) {
  var t = text.trim();
  if (t.isEmpty) return (url: null, error: 'Enter the server address.');
  if (!t.contains('://')) t = 'https://$t';
  final Uri url;
  try {
    url = Uri.parse(t);
  } on FormatException {
    return (url: null, error: 'That is not a web address.');
  }
  if (url.host.isEmpty) {
    return (url: null, error: 'That is not a web address.');
  }
  const local = {'localhost', '127.0.0.1', '::1'};
  final ok =
      url.scheme == 'https' ||
      (url.scheme == 'http' && local.contains(url.host));
  if (!ok) {
    return (
      url: null,
      error: 'Use an https address (http only works for this computer).',
    );
  }
  if (url.hasQuery || url.hasFragment || url.userInfo.isNotEmpty) {
    return (url: null, error: 'Enter only the address, without ? or #.');
  }
  var path = url.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return (url: url.replace(path: path), error: null);
}
