import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../services/mock/mock_server.dart';
import '../services/mock/mock_table.dart';

/// The app's mock server: at most one, serving one collection's saved
/// examples. Lives for the whole app session, so that a mock keeps running
/// while requests are sent to it from the editor.
///
/// It holds nothing while stopped. While running, the route table is
/// rebuilt only when the workspace changed *and* something then asks for it
/// (a request arriving, or the screen drawing), never per keystroke.
class MockController extends ChangeNotifier {
  MockController({
    required this.collectionById,
    required this.variablesFor,
    required this.workspace,
  }) {
    workspace.addListener(_workspaceChanged);
  }

  /// Finds a collection of the workspace by id.
  final CollectionModel? Function(String id) collectionById;

  /// The variables a collection's URLs and examples resolve against.
  final Map<String, String> Function(CollectionModel c) variablesFor;

  /// Notifies whenever the workspace may have changed.
  final Listenable workspace;

  MockServer? _server;
  String? _collectionId;
  MockTable? _table;
  bool _stale = true;
  bool _busy = false;
  bool _disposed = false;
  Timer? _tick;

  /// Why the last start failed, in words for the user.
  String? error;

  /// Addresses other devices can use, when listening on the network.
  List<String> lanUrls = const [];

  /// Counts up (at most a few times a second) while requests arrive, for
  /// views that show the log.
  final ValueNotifier<int> activity = ValueNotifier(0);

  bool get running => _server != null;

  /// A start or stop is in progress.
  bool get busy => _busy;

  /// The collection being served.
  String? get collectionId => _collectionId;

  int get port => _server?.port ?? 0;
  String get localUrl => _server?.localUrl ?? '';
  MockServerConfig? get config => _server?.config;
  MockLog? get log => _server?.log;
  int get total => _server?.total ?? 0;
  int get matched => _server?.matched ?? 0;

  /// The routes [c] would be, or is being, served with.
  MockTable tableFor(CollectionModel c) {
    if (running && c.id == _collectionId) return _current();
    return MockTable.compile(c, variablesFor(c));
  }

  /// Starts serving [c] with [settings]. Returns false, with [error] set,
  /// when the port cannot be opened. A server already running is stopped
  /// first.
  Future<bool> start(CollectionModel c, MockSettings settings) async {
    if (_busy) return false;
    _busy = true;
    error = null;
    notifyListeners();
    try {
      await _stopServer();
      _collectionId = c.id;
      _stale = true;
      final table = _current();
      final server = await MockServer.start(
        table,
        config: MockServerConfig(
          port: settings.port,
          lan: settings.lan,
          cors: settings.cors,
          delayMs: settings.delayMs,
        ),
        tableSource: _current,
      );
      if (_disposed) {
        await server.stop();
        return false;
      }
      server.onHit = _onHit;
      _server = server;
      lanUrls = settings.lan ? await _lanUrls(server.port) : const [];
      return true;
    } on SocketException catch (e) {
      final why = e.osError?.message ?? e.message;
      error = settings.port != 0 && settings.port < 1024
          ? 'Port ${settings.port} cannot be opened ($why). Ports below 1024 '
                'usually need administrator rights; try 4010.'
          : 'Port ${settings.port} cannot be opened ($why). Another program '
                'may be using it; choose a different port.';
      _collectionId = null;
      _table = null;
      return false;
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> stop() async {
    if (_busy || !running) return;
    _busy = true;
    notifyListeners();
    try {
      await _stopServer();
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _stopServer() async {
    final s = _server;
    _server = null;
    _collectionId = null;
    _table = null;
    lanUrls = const [];
    _tick?.cancel();
    _tick = null;
    await s?.stop();
  }

  MockTable _current() {
    final kept = _table;
    if (kept != null && !_stale) return kept;
    final id = _collectionId;
    final c = id == null ? null : collectionById(id);
    // A deleted collection leaves an empty table: every request gets 404
    // until the server is stopped.
    final table = c == null
        ? MockTable.empty(kept?.collectionName ?? '')
        : MockTable.compile(c, variablesFor(c));
    _table = table;
    _stale = false;
    return table;
  }

  void _workspaceChanged() {
    if (running) _stale = true;
  }

  void _onHit(MockHit _) {
    // Coalesce: a busy mock must not repaint the screen per request.
    _tick ??= Timer(const Duration(milliseconds: 250), () {
      _tick = null;
      if (!_disposed) activity.value++;
    });
  }

  static Future<List<String>> _lanUrls(int port) async {
    try {
      final found = await NetworkInterface.list(type: InternetAddressType.IPv4);
      return [
        for (final i in found)
          for (final a in i.addresses)
            if (!a.isLoopback && !a.isLinkLocal) 'http://${a.address}:$port',
      ];
    } catch (_) {
      return const [];
    }
  }

  @override
  void dispose() {
    _disposed = true;
    workspace.removeListener(_workspaceChanged);
    _tick?.cancel();
    final s = _server;
    _server = null;
    s?.stop();
    activity.dispose();
    super.dispose();
  }
}
