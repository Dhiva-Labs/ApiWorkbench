import 'api/cloud_api.dart';
import 'api/transport.dart';
import 'auth/auth.dart';
import 'auth/session_manager.dart';
import 'config.dart';
import 'errors.dart';
import 'net/wire.dart';
import 'sync/conflict.dart';
import 'sync/local_doc_store.dart';
import 'sync/sync_engine.dart';

/// The way into Dhiva Developer Cloud: sign-in, the account API and sync.
///
/// Making one does no I/O of any kind, and nothing reaches the network
/// until a person signs in through [auth]. Every call that needs a session
/// throws [NotSignedInException] before sending anything when there is
/// none. Signing out revokes the session, forgets the tokens and all sync
/// state, and leaves the app's files untouched.
///
/// ```dart
/// final cloud = DhivaCloud(DhivaCloudConfig(
///   baseUrl: Uri.parse('https://cloud.dhivalabs.com'),
///   clientId: 'mockstudio',
///   deviceName: Platform.localHostname,
///   tokenStore: myKeychainStore,
///   syncStateStore: FileSyncStateStore(File('$dataDir/cloud-sync.json')),
/// ));
/// await cloud.auth.restore();
/// ```
class DhivaCloud {
  /// Creates the client for [config]. Does no I/O.
  factory DhivaCloud(DhivaCloudConfig config) {
    final wire = Wire(config);
    final sessions = SessionManager(config, wire);
    final transport = Transport(config, sessions, wire);
    return DhivaCloud._(
      config,
      wire,
      sessions,
      transport,
      Auth(config, sessions, wire),
      CloudApi(transport),
    );
  }

  DhivaCloud._(
    this.config,
    this._wire,
    this._sessions,
    this._transport,
    this.auth,
    this.api,
  );

  /// The configuration in use.
  final DhivaCloudConfig config;

  final Wire _wire;
  final SessionManager _sessions;
  final Transport _transport;
  final _engines = <SyncEngine>{};
  bool _closed = false;

  /// Signing in and out, and who is signed in.
  final Auth auth;

  /// The account, workspaces and projects.
  final CloudApi api;

  /// A sync engine for [workspaceId], syncing the documents of [kinds]
  /// that [store] holds. Creating it does no I/O.
  ///
  /// [duplicate] makes the copy kept when a conflict is resolved by keeping
  /// both versions; [resolver] decides conflicts and keeps both by default.
  /// See [SyncEngine] for the timing parameters.
  SyncEngine syncEngine({
    required String workspaceId,
    required LocalDocStore store,
    required Set<String> kinds,
    required DuplicateDoc duplicate,
    ConflictResolver resolver = keepBothResolver,
    Duration localChangeDelay = const Duration(seconds: 2),
    Duration eventDelay = const Duration(milliseconds: 300),
    Duration pollInterval = const Duration(seconds: 30),
    int? pageSize,
  }) {
    if (_closed) throw StateError('The cloud client has been closed.');
    final engine = SyncEngine.internal(
      transport: _transport,
      wire: _wire,
      sessions: _sessions,
      state: config.syncStateStore,
      workspaceId: workspaceId,
      store: store,
      kinds: kinds,
      duplicate: duplicate,
      resolver: resolver,
      localChangeDelay: localChangeDelay,
      eventDelay: eventDelay,
      pollInterval: pollInterval,
      pageSize: pageSize,
    );
    _engines.add(engine);
    return engine;
  }

  /// Stops every sync engine, ends any sign-in in progress and releases
  /// the connections the package opened. The session stays stored; this
  /// is for shutting the app down, not signing out.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await auth.cancelSignIn();
    for (final engine in List.of(_engines)) {
      await engine.dispose();
    }
    _engines.clear();
    await _sessions.dispose();
    _wire.close();
  }
}
