import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../models/models.dart';
import '../services/memory_release.dart';
import '../services/assertions.dart' show wantsContract;
import '../services/cookie_store.dart';
import '../services/executor.dart';
import '../services/flows/flow_model.dart' show runsAsFlow;
import '../services/http_service.dart';
import '../services/scripting/engine_factory.dart';
import '../services/scripting/script_engine.dart';
import '../services/scripting/script_trust.dart';
import '../services/secret_store.dart';
import '../services/sound_service.dart';
import '../services/spec_store.dart';
import '../services/storage.dart';
import '../services/var_scopes.dart';
import '../services/version_history.dart';
import '../ui/help_tip.dart';
import 'console_log.dart';
import 'mock_controller.dart';

/// One open editor tab: a working copy of a request plus its latest response.
class RequestTab {
  RequestTab({required this.request, this.sourceCollectionId});

  final String id = newId();
  RequestModel request;
  String? sourceCollectionId; // set when the tab was opened from a collection
  ResponseData? response;
  List<AssertionResult> assertionResults = [];

  /// `pm.test` results and the script failure of the last send, if any.
  List<ScriptTestResult> scriptTests = [];
  String? scriptError;

  /// `pm.visualizer.set` output of the last send.
  VisualizerOutput? visualizer;
  bool loading = false;
  bool dirty = false;

  /// Live connection of a non-HTTP tab (WebSocket, MQTT, ...). Owned and
  /// disposed by that protocol's view; closed when the tab closes.
  Object? session;

  /// The last Run flow of a WebSocket, SSE or gRPC tab, and whether one is
  /// running now.
  ExecResult? flowRun;
  bool flowRunning = false;
}

/// A protocol session that must be closed with its tab.
abstract interface class TabSession {
  void close();
}

class AppState extends ChangeNotifier {
  AppState({Storage? storage, SoundService? sounds})
    : _storage = storage ?? Storage(),
      sounds = sounds ?? SoundService() {
    _init();
  }

  final Storage _storage;
  final HttpService http = HttpService();

  /// Where credentials are kept: the system keychain or, without one, an
  /// owner-only file in the data folder (issue #61). Shown in Settings.
  SecretStorageStatus get secretStorage => _storage.secrets.status;

  /// Script engine for this platform; null when none is available.
  /// Reads its sandbox from the asset bundle, which on Android lives
  /// inside the APK rather than on disk.
  final ScriptEngine? scripts = createScriptEngine(
    loadAsset: rootBundle.loadString,
  );
  late final RequestExecutor executor = RequestExecutor(http, engine: scripts);
  late final PersistentCookieJar cookies = PersistentCookieJar(_storage);
  late final CollectionHistory collectionHistory = CollectionHistory(_storage);

  /// The OpenAPI specs "Matches the OpenAPI spec" checks use.
  late final SpecStore specs = SpecStore(_storage);

  /// Every exchange and script line, for the console panel.
  final ConsoleLog console = ConsoleLog();

  /// The built-in mock server (nothing is allocated until it is started).
  late final MockController mock = MockController(
    collectionById: collectionById,
    variablesFor: (c) => scopesFor(c.id).resolve(),
    workspace: this,
  );
  StreamSubscription<Object>? _exchangeSub;

  /// Injected in tests so the sound library lives in a temp directory.
  final SoundService sounds;

  bool loaded = false;
  bool _disposed = false;

  /// Why the saved data could not be read at start, or null. [loaded] stays
  /// false; the home screen shows this with [dataFolder] and offers
  /// [retryLoad].
  String? loadError;

  /// The folder the data files are in, when the system can tell; found only
  /// after a failed load, for the message shown with [loadError].
  String? dataFolder;

  @override
  void dispose() {
    _disposed = true;
    _exchangeSub?.cancel();
    for (final t in tabs) {
      _closeSession(t);
    }
    mock.dispose();
    http.dispose();
    scripts?.dispose();
    console.dispose();
    tabs.clear();
    super.dispose();
  }

  final List<RequestTab> tabs = [];
  int activeTabIndex = 0;

  List<CollectionModel> collections = [];
  List<EnvironmentModel> environments = [];

  /// The Globals scope: seen by every request, lowest precedence.
  List<KV> globals = [];
  String? activeEnvironmentId;
  List<HistoryEntry> history = [];
  AppSettings settings = AppSettings();

  RequestTab? get activeTab =>
      tabs.isEmpty ? null : tabs[activeTabIndex.clamp(0, tabs.length - 1)];

  EnvironmentModel? get activeEnvironment {
    for (final e in environments) {
      if (e.id == activeEnvironmentId) return e;
    }
    return null;
  }

  Map<String, String> get activeVars => kvMap(activeEnvironment?.variables);

  /// Values of every secret variable (globals, collections,
  /// environments), initial and current, for masking in the console, docs
  /// and exports.
  Set<String> get secretValues => {
    for (final list in [
      globals,
      for (final c in collections) c.variables,
      for (final e in environments) e.variables,
    ])
      for (final v in list)
        if (v.secret) ...[
          if (v.value.isNotEmpty) v.value,
          if ((v.current ?? '').isNotEmpty) v.current!,
        ],
  };

  /// Values captured by requests outside any collection while no
  /// environment is active; kept for this session only.
  final Map<String, String> sessionVars = {};

  CollectionModel? collectionById(String? id) {
    if (id == null) return null;
    for (final c in collections) {
      if (c.id == id) return c;
    }
    return null;
  }

  /// Live variable scopes for a request in [collectionId] (or none).
  VarScopes scopesFor(String? collectionId) => VarScopes(
    globals: globals,
    collection: collectionById(collectionId)?.variables,
    environment: activeEnvironment?.variables,
    session: sessionVars,
  );

  /// Variables for a request: globals, collection, session captures, then
  /// the active environment (highest), matching Postman's scope order.
  Map<String, String> varsFor(String? collectionId) =>
      scopesFor(collectionId).resolve();

  /// Saves what an execution changed (variables) and logs its script
  /// output. Used by the editor and the runner.
  void absorb(VarScopes scopes, ExecResult result) {
    if (scopes.environmentChanged) {
      _storage.saveEnvironments(environments, activeEnvironmentId);
    }
    if (scopes.collectionChanged) _storage.saveCollections(collections);
    if (scopes.globalsChanged) _storage.saveGlobals(globals);
    scopes
      ..environmentChanged = false
      ..collectionChanged = false
      ..globalsChanged = false;
    console.addLines(result.logs);
  }

  Future<void> _init() async {
    try {
      await _load();
    } catch (e) {
      // One file that cannot be read must not leave the app on its spinner
      // for good: say so instead, and let the user try again.
      await _findDataFolder();
      if (_disposed) return;
      loadError = '$e';
      notifyListeners();
    }
  }

  Future<void> _findDataFolder() async {
    try {
      dataFolder = await _storage.folderPath();
    } catch (_) {
      // The message then goes without the folder.
    }
  }

  /// Data files that were set aside at start because they could not be
  /// read, by the names they have now in [dataFolder]. The app started
  /// without what they hold; the home screen says so once.
  List<String> get setAsideFiles => _storage.setAsideFiles;

  /// Why the newest save did not reach the disk, or null while saving
  /// works. The home screen shows it for as long as it lasts.
  ValueListenable<String?> get saveError => _storage.saveError;

  /// Reads the data folder again after a failed load (see [loadError]).
  Future<void> retryLoad() async {
    if (loaded || loadError == null) return;
    loadError = null;
    notifyListeners();
    await _exchangeSub?.cancel();
    _exchangeSub = null;
    await _init();
  }

  Future<void> _load() async {
    collections = await _storage.loadCollections();
    final (envs, activeId) = await _storage.loadEnvironments();
    environments = envs;
    activeEnvironmentId = activeId;
    history = await _storage.loadHistory();
    globals = await _storage.loadGlobals();
    settings = await _storage.loadSettings();
    await cookies.load();
    http.cookieJar = cookies;
    _exchangeSub = http.exchanges.listen(console.addExchange);
    hoverHelpEnabled.value = settings.hoverHelp;
    if (_disposed) return;
    http.configure(settings);
    if (_storage.setAsideFiles.isNotEmpty) await _findDataFolder();
    if (_disposed) return;
    if (tabs.isEmpty) newTab();
    loaded = true;
    notifyListeners();
  }

  /// Writes everything that is saved lazily (cookies, collection history,
  /// queued files). Called when the app is hidden or about to exit.
  Future<void> flushPending() async {
    await cookies.flush();
    // History writes go through storage, so storage drains last.
    await collectionHistory.flush();
    await _storage.flush();
  }

  /// Lets UI trigger a rebuild after mutating owned services (sound library).
  void notifyRefresh() => notifyListeners();

  void updateSettings(AppSettings s) {
    settings = s;
    hoverHelpEnabled.value = s.hoverHelp;
    http.configure(s);
    _storage.saveSettings(s);
    notifyListeners();
  }

  /// Merges an imported workspace: same-id items are replaced, new ones
  /// added. Returns (collections, environments) counts actually imported.
  (int, int) mergeWorkspace(
    List<CollectionModel> cols,
    List<EnvironmentModel> envs,
  ) {
    for (final c in cols) {
      collections.removeWhere((x) => x.id == c.id);
      collections.add(c);
    }
    for (final e in envs) {
      environments.removeWhere((x) => x.id == e.id);
      environments.add(e);
    }
    if (cols.isNotEmpty) _storage.saveCollections(collections);
    if (envs.isNotEmpty) {
      _storage.saveEnvironments(environments, activeEnvironmentId);
    }
    _refreshTabs({for (final c in cols) c.id});
    notifyListeners();
    return (cols.length, envs.length);
  }

  /// After the collections [ids] were replaced (a restored version, an
  /// import of the same collection): open tabs without unsaved edits show
  /// their request as it is now, and close when it is gone. Otherwise the
  /// next save would quietly put the old copy back. Tabs with unsaved
  /// edits are left alone; saving them is the user's own choice.
  void _refreshTabs(Set<String> ids) {
    for (var i = tabs.length - 1; i >= 0; i--) {
      final t = tabs[i];
      if (t.dirty || !ids.contains(t.sourceCollectionId)) continue;
      RequestModel? now;
      for (final r in collectionById(t.sourceCollectionId)!.requests) {
        if (r.id == t.request.id) now = r;
      }
      if (now == null) {
        closeTab(i);
      } else {
        t.request = now.clone(sameId: true);
      }
    }
  }

  /// Adds the collections and environments of an import (see
  /// [mergeWorkspace]). The collections start untrusted: their scripts run
  /// only once the user allows them (see [allowImportedScripts]).
  (int, int) addImported(
    List<CollectionModel> cols,
    List<EnvironmentModel> envs,
  ) {
    for (final c in cols) {
      c.untrusted = true;
    }
    return mergeWorkspace(cols, envs);
  }

  /// Names of [imported] globals that already exist here with another
  /// value, which [mergeGlobals] would replace only when asked to.
  List<String> conflictingGlobals(List<KV> imported) => {
    for (final v in imported)
      if (globals.any(
        (g) =>
            g.key == v.key &&
            (g.value != v.value || g.effective != v.effective),
      ))
        v.key,
  }.toList();

  /// Adds imported globals. A name that already exists keeps its value
  /// unless [overwrite] is set; then it gets the imported variable.
  /// Returns how many were added or replaced.
  int mergeGlobals(List<KV> imported, {bool overwrite = false}) {
    var n = 0;
    for (final v in imported) {
      if (v.key.isEmpty) continue;
      final exists = globals.any((x) => x.key == v.key);
      if (exists && !overwrite) continue;
      globals.removeWhere((x) => x.key == v.key);
      globals.add(v);
      n++;
    }
    if (n > 0) updateGlobals();
    return n;
  }

  /// Persists after editing [globals] in place.
  void updateGlobals() {
    _storage.saveGlobals(globals);
    notifyListeners();
  }

  /// Adds imported requests into an existing collection instead of creating
  /// new ones. Requests keep their folders, nested under [folder]; with
  /// [groupByCollection] each imported collection gets its own folder.
  /// Imported collection variables are added only where [target] has no
  /// variable of that name, so existing values are never overwritten.
  ({int requests, int variables}) addToCollection(
    CollectionModel target,
    List<CollectionModel> imported, {
    String folder = '',
    bool groupByCollection = false,
  }) {
    String join(String a, String b) =>
        a.isEmpty ? b : (b.isEmpty ? a : '$a/$b');
    var requests = 0;
    var variables = 0;
    for (final c in imported) {
      final base = groupByCollection
          ? join(folder, c.name.replaceAll('/', '∕'))
          : folder;
      for (final r in c.requests) {
        r.folder = join(base, r.folder);
        target.requests.add(r);
        requests++;
        // Imported scripts make the whole collection ask before scripts
        // run again.
        if (requestHasScripts(r, null)) target.untrusted = true;
      }
      for (final v in c.variables) {
        if (v.key.isEmpty || target.variables.any((x) => x.key == v.key)) {
          continue;
        }
        target.variables.add(v);
        variables++;
      }
      // Libraries the target lacks come along; being imported code, they
      // make it ask before scripts run, like imported scripts do.
      for (final e in c.libraries.entries) {
        if (target.libraries.containsKey(e.key)) continue;
        target.libraries[e.key] = e.value;
        target.untrusted = true;
      }
    }
    _persistCollections();
    return (requests: requests, variables: variables);
  }

  // ---------------- Tabs ----------------

  void newTab([RequestModel? request, String? sourceCollectionId]) {
    tabs.add(
      RequestTab(
        request: request ?? RequestModel(),
        sourceCollectionId: sourceCollectionId,
      ),
    );
    activeTabIndex = tabs.length - 1;
    notifyListeners();
  }

  void openRequest(RequestModel r, {String? collectionId}) {
    // Re-focus an existing tab editing the same saved request.
    for (var i = 0; i < tabs.length; i++) {
      if (tabs[i].request.id == r.id) {
        activeTabIndex = i;
        notifyListeners();
        return;
      }
    }
    newTab(r.clone(sameId: true), collectionId);
  }

  void _closeSession(RequestTab t) {
    final session = t.session;
    if (session is TabSession) session.close();
    t.session = null;
  }

  void closeTab(int index) {
    executor.cancel(tabs[index].id);
    executor.cancel(_flowTabId(tabs[index]), 'The tab was closed.');
    _closeSession(tabs[index]);
    tabs.removeAt(index);
    // A closed tab may have held a large response or a long message log.
    MemoryRelease.soon();
    if (tabs.isEmpty) {
      newTab();
      return;
    }
    // Closing a tab to the left moves the active one a place down; keep it
    // active rather than its right-hand neighbour.
    if (index < activeTabIndex) activeTabIndex--;
    if (activeTabIndex >= tabs.length) activeTabIndex = tabs.length - 1;
    notifyListeners();
  }

  void selectTab(int index) {
    activeTabIndex = index;
    notifyListeners();
  }

  /// Call after mutating the active tab's request from the editor.
  void touchActive() {
    final t = activeTab;
    if (t != null) t.dirty = true;
    notifyListeners();
  }

  // ---------------- Imported scripts ----------------

  /// Asks the user whether scripts that were never allowed may run (an
  /// imported collection's, or a request's that came from one); set by
  /// the UI. Without it such scripts are skipped.
  Future<ScriptConsent> Function(ScriptConsentQuestion question)?
  askScriptConsent;

  bool _askingScriptConsent = false;

  /// Whether sending [requests] from the collection [collectionId] would
  /// run scripts that were never allowed: an imported collection's, or a
  /// request's own that came from one (see
  /// [RequestModel.untrustedScripts]).
  bool scriptConsentNeeded(
    String? collectionId,
    Iterable<RequestModel> requests,
  ) =>
      scripts != null &&
      settings.scriptsEnabled &&
      needsScriptConsent(collectionById(collectionId), requests);

  /// Called before sending [requests] from the collection [collectionId].
  /// When [scriptConsentNeeded], asks once ([ask], else
  /// [askScriptConsent]): Allow trusts the collection and the requests
  /// from now on, Run without scripts sends with the scripts skipped.
  /// Returns false when the user cancels.
  Future<bool> allowImportedScripts(
    String? collectionId,
    Iterable<RequestModel> requests, {
    Future<ScriptConsent> Function(ScriptConsentQuestion question)? ask,
  }) async {
    if (!scriptConsentNeeded(collectionId, requests)) return true;
    final c = collectionById(collectionId);
    final question = scriptConsentQuestion(c, requests)!;
    final asker = ask ?? askScriptConsent;
    if (asker == null) return true; // the executor skips them
    if (_askingScriptConsent) return false;
    _askingScriptConsent = true;
    final ScriptConsent answer;
    try {
      answer = await asker(question);
    } finally {
      _askingScriptConsent = false;
    }
    if (_disposed) return false;
    switch (answer) {
      case ScriptConsent.allow:
        if (c != null) trustCollection(c);
        _trustRequests(c, requests);
        return true;
      case ScriptConsent.skipScripts:
        return true;
      case ScriptConsent.cancel:
        return false;
    }
  }

  /// Lets [c]'s scripts run from now on.
  void trustCollection(CollectionModel c) {
    if (!c.untrusted) return;
    c.untrusted = false;
    _storage.saveCollections(collections);
    notifyListeners();
  }

  /// Lets the own scripts of [requests] run from now on, and those of
  /// their saved copies in [c].
  void _trustRequests(CollectionModel? c, Iterable<RequestModel> requests) {
    var saved = false;
    for (final r in requests) {
      if (!r.untrustedScripts) continue;
      r.untrustedScripts = false;
      for (final copy in c?.requests ?? const <RequestModel>[]) {
        if (copy.id == r.id && copy.untrustedScripts) {
          copy.untrustedScripts = false;
          saved = true;
        }
      }
    }
    if (saved) _storage.saveCollections(collections);
  }

  // ---------------- Sending ----------------

  Future<void> sendActive() async {
    final tab = activeTab;
    if (tab == null || tab.loading) return;
    if (tab.request.kind != RequestKind.http) return; // protocols connect
    if (scriptConsentNeeded(tab.sourceCollectionId, [tab.request])) {
      if (!await allowImportedScripts(tab.sourceCollectionId, [tab.request])) {
        return;
      }
      if (_disposed || tab.loading || !tabs.contains(tab)) return;
    }
    tab.loading = true;
    tab.response = null;
    tab.assertionResults = [];
    tab.scriptTests = [];
    tab.scriptError = null;
    tab.visualizer = null;
    notifyListeners();

    final collection = collectionById(tab.sourceCollectionId);
    final scopes = scopesFor(tab.sourceCollectionId);
    final ExecResult result;
    try {
      final contract = wantsContract(tab.request)
          ? await specs.forCollection(collection)
          : null;
      result = await executor.execute(
        tab.request,
        ExecContext(
          scopes: scopes,
          collection: collection,
          tabId: tab.id,
          contract: contract,
          onAuthUpdated: () {
            if (collection != null) _storage.saveCollections(collections);
            tab.dirty = true;
          },
        ),
      );
    } catch (e) {
      // An unexpected failure is shown as the response, never left as a
      // tab that spins forever.
      tab.loading = false;
      if (_disposed || !tabs.contains(tab)) return;
      tab.response = ResponseData(error: 'The request failed: $e');
      notifyListeners();
      return;
    } finally {
      tab.loading = false;
    }
    if (_disposed || !tabs.contains(tab)) return;
    final res = result.response;
    tab.response = res;
    tab.assertionResults = result.assertions;
    tab.scriptTests = result.scriptTests;
    tab.scriptError = result.scriptError;
    tab.visualizer = result.visualizer;
    absorb(scopes, result);

    if (settings.chaosMode) {
      // Fire and forget — a missing player must never block the response.
      sounds.playForStatus(
        settings.chaosRules,
        res.statusCode,
        isError: res.error != null,
      );
    }

    // A request whose scripts were not allowed keeps that mark in
    // History, so reopening it asks again before they run.
    final untrusted =
        (collection?.untrusted ?? false) || tab.request.untrustedScripts;
    history.insert(
      0,
      HistoryEntry(
        request: tab.request.clone()
          ..examples = []
          ..body = historyBody(tab.request.body)
          ..untrustedScripts = untrusted,
        statusCode: res.statusCode,
        durationMs: res.durationMs,
        at: DateTime.now(),
      ),
    );
    if (history.length > 100) history.removeRange(100, history.length);
    _storage.saveHistory(history);
    notifyListeners();
  }

  void cancelActive() {
    final tab = activeTab;
    if (tab != null) executor.cancel(tab.id);
  }

  // ---------------- Flows ----------------

  static String _flowTabId(RequestTab tab) => 'flow-${tab.id}';

  /// Runs the flow of [tab]'s WebSocket, SSE or gRPC request on its own
  /// connection (the tab's manual connection is left alone): pre-request
  /// scripts, the steps, then the test scripts with `pm.messages`. Asks
  /// first when scripts that were never allowed would run. The result is
  /// kept in [RequestTab.flowRun]; captures and script writes are saved.
  Future<void> runFlow(RequestTab tab) async {
    if (tab.flowRunning || !runsAsFlow(tab.request.kind)) return;
    if (scriptConsentNeeded(tab.sourceCollectionId, [tab.request])) {
      if (!await allowImportedScripts(tab.sourceCollectionId, [tab.request])) {
        return;
      }
      if (_disposed || tab.flowRunning || !tabs.contains(tab)) return;
    }
    tab.flowRunning = true;
    tab.flowRun = null;
    notifyListeners();
    final scopes = scopesFor(tab.sourceCollectionId);
    ExecResult result;
    try {
      result = await executor.execute(
        tab.request,
        ExecContext(
          scopes: scopes,
          collection: collectionById(tab.sourceCollectionId),
          tabId: _flowTabId(tab),
          source: 'flow',
        ),
      );
    } catch (e) {
      // Shown as the outcome, never left as a run that spins forever.
      result = ExecResult(
        response: ResponseData(error: 'The flow could not run: $e'),
        sent: tab.request,
      );
    } finally {
      tab.flowRunning = false;
    }
    if (_disposed || !tabs.contains(tab)) return;
    tab.flowRun = result;
    absorb(scopes, result);
    notifyListeners();
  }

  /// Stops [tab]'s running flow.
  void stopFlow(RequestTab tab) => executor.cancel(_flowTabId(tab), 'Stopped.');

  // ---------------- Collections ----------------

  CollectionModel addCollection(String name) {
    final c = CollectionModel(name: name);
    collections.add(c);
    _persistCollections();
    return c;
  }

  void renameCollection(CollectionModel c, String name) {
    c.name = name;
    _persistCollections();
  }

  void deleteCollection(CollectionModel c) {
    collections.remove(c);
    _persistCollections();
    // Its version history goes with it, or the file would stay for good.
    collectionHistory.forget(c.id);
  }

  /// Saves the active tab's request into [collection] (updating in place if it
  /// already lives there).
  void saveActiveTo(CollectionModel collection, {String? name}) {
    final tab = activeTab;
    if (tab == null) return;
    if (name != null && name.isNotEmpty) tab.request.name = name;

    // Replace the saved copy where it is, so saving keeps the request's
    // place in the collection; remove copies from other collections.
    final saved = tab.request.clone(sameId: true);
    final at = collection.requests.indexWhere((r) => r.id == saved.id);
    for (final c in collections) {
      if (c != collection) c.requests.removeWhere((r) => r.id == saved.id);
    }
    if (at >= 0) {
      collection.requests[at] = saved;
    } else {
      collection.requests.add(saved);
    }
    tab.sourceCollectionId = collection.id;
    tab.dirty = false;
    _persistCollections();
  }

  void deleteRequest(CollectionModel c, RequestModel r) {
    c.requests.remove(r);
    _persistCollections();
  }

  void duplicateRequest(CollectionModel c, RequestModel r) {
    final copy = r.clone()..name = '${r.name} (copy)';
    c.requests.insert(c.requests.indexOf(r) + 1, copy);
    _persistCollections();
  }

  /// Persists after editing a collection in place (e.g. its variables).
  void updateCollections() => _persistCollections();

  void _persistCollections() {
    _storage.saveCollections(collections);
    collectionHistory.record(collections);
    notifyListeners();
  }

  // ---------------- Environments ----------------

  EnvironmentModel addEnvironment(String name) {
    final e = EnvironmentModel(name: name);
    environments.add(e);
    activeEnvironmentId ??= e.id;
    _persistEnvironments();
    return e;
  }

  void updateEnvironment() => _persistEnvironments();

  void deleteEnvironment(EnvironmentModel e) {
    environments.remove(e);
    if (activeEnvironmentId == e.id) activeEnvironmentId = null;
    _persistEnvironments();
  }

  void setActiveEnvironment(String? id) {
    activeEnvironmentId = id;
    _persistEnvironments();
  }

  void _persistEnvironments() {
    _storage.saveEnvironments(environments, activeEnvironmentId);
    notifyListeners();
  }

  // ---------------- History ----------------

  void clearHistory() {
    history.clear();
    _storage.saveHistory(history);
    notifyListeners();
  }
}
