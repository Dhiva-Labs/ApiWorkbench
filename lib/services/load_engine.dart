import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models/models.dart';
import 'assertions.dart';
import 'captures.dart';
import 'contract_check.dart';
import 'http_service.dart';
import 'load_log.dart';
import 'private_dir.dart';
import 'redact.dart';

/// Load tests skip "Matches the OpenAPI spec", with this reason.
const _noContract = CheckContext(
  spec: ContractSpec.missing(
    'Contract checks are not run in load tests; run the collection to '
    'check responses against the spec.',
  ),
);

/// Fixed-size latency histogram: memory stays constant however many requests
/// are recorded (1 ms resolution < 1 s, 10 ms < 10 s, 100 ms < 130 s).
class LatencyHistogram {
  static const _size = 3101;
  final Int32List _buckets = Int32List(_size);
  int count = 0;
  int sumMs = 0;
  int minMs = 0;
  int maxMs = 0;

  static int _index(int ms) {
    if (ms < 1000) return ms < 0 ? 0 : ms;
    if (ms < 10000) return 1000 + (ms - 1000) ~/ 10;
    if (ms < 130000) return 1900 + (ms - 10000) ~/ 100;
    return _size - 1;
  }

  static int _valueOf(int index) {
    if (index < 1000) return index;
    if (index < 1900) return 1000 + (index - 1000) * 10;
    return 10000 + (index - 1900) * 100;
  }

  void record(int ms) {
    _buckets[_index(ms)]++;
    if (count == 0 || ms < minMs) minMs = ms;
    if (ms > maxMs) maxMs = ms;
    count++;
    sumMs += ms;
  }

  double get meanMs => count == 0 ? 0 : sumMs / count;

  /// Adds everything [other] recorded to this histogram.
  void add(LatencyHistogram other) {
    if (other.count == 0) return;
    for (var i = 0; i < _size; i++) {
      _buckets[i] += other._buckets[i];
    }
    if (count == 0 || other.minMs < minMs) minMs = other.minMs;
    if (other.maxMs > maxMs) maxMs = other.maxMs;
    count += other.count;
    sumMs += other.sumMs;
  }

  /// Approximate [p]th percentile (0–100) in ms.
  int percentile(double p) {
    if (count == 0) return 0;
    final target = max(1, (count * p / 100).ceil());
    var seen = 0;
    for (var i = 0; i < _size; i++) {
      seen += _buckets[i];
      if (seen >= target) return min(_valueOf(i), maxMs);
    }
    return maxMs;
  }
}

/// One request in a load test plus the values to capture from its response.
class LoadStep {
  LoadStep(
    this.request, {
    this.enabled = true,
    Map<String, String>? extract,
    this.auth,
  }) : extract = extract ?? {};

  final RequestModel request;
  bool enabled;

  /// The auth to use when the request inherits it (resolved from its
  /// folder or collection); null = the request's own.
  final AuthConfig? auth;

  /// Variable name → source: `body.<path>` (or a bare JSON path such as
  /// `data.items[0].id`), `header.<name>` or `status`. Captured values are
  /// available to later steps as `{{name}}`.
  Map<String, String> extract;
}

class LoadTestConfig {
  LoadTestConfig({
    this.virtualUsers = 5,
    this.iterations = 10,
    this.durationSec = 0,
    this.rampUpSec = 0,
    this.thinkTimeMs = 0,
    this.parallel = false,
    this.stopOnFailure = true,
    this.untilStopped = false,
    this.recordLog = true,
    this.bodies = BodyCapture.failures,
  });

  static const maxVirtualUsers = 1000;

  /// Concurrent simulated users.
  int virtualUsers;

  /// Rounds per user; ignored when [durationSec] > 0.
  int iterations;
  int durationSec;

  /// Users start staggered across this many seconds.
  int rampUpSec;

  /// Pause after each step (sequential) or iteration (parallel).
  int thinkTimeMs;

  /// Fire every step of an iteration at once instead of one by one.
  bool parallel;

  /// Sequential mode: abandon the iteration at the first failing step.
  bool stopOnFailure;

  /// Keep repeating iterations until Stop is pressed (ignores [iterations]
  /// and [durationSec]).
  bool untilStopped;

  /// Write every call to a log that can be saved as a report.
  bool recordLog;

  /// Which response bodies the log keeps (only when [recordLog]).
  BodyCapture bodies;
}

/// The counters of one step, without its request: what a run on a
/// background thread sends to the screen.
class StepCounts {
  LatencyHistogram hist = LatencyHistogram();
  int passed = 0;
  int failed = 0;
  Map<int, int> statusCounts = {};
  Map<String, int> errors = {};

  void add(StepCounts o) {
    hist.add(o.hist);
    passed += o.passed;
    failed += o.failed;
    o.statusCounts.forEach(
      (k, v) => statusCounts[k] = (statusCounts[k] ?? 0) + v,
    );
    o.errors.forEach((k, v) {
      // The same few distinct messages as one engine keeps.
      if (errors.containsKey(k) || errors.length < 5) {
        errors[k] = (errors[k] ?? 0) + v;
      }
    });
  }
}

class StepStats {
  StepStats(this.request, {String? url}) : url = url ?? request.url;
  final RequestModel request;

  /// The request URL as reports show it, with credentials masked.
  final String url;
  StepCounts counts = StepCounts();
  LatencyHistogram get hist => counts.hist;
  int get passed => counts.passed;
  int get failed => counts.failed;
  Map<int, int> get statusCounts => counts.statusCounts;
  Map<String, int> get errors => counts.errors;

  int get count => hist.count;

  void _record(int status, int ms, bool pass, String? error) {
    hist.record(ms);
    pass ? counts.passed++ : counts.failed++;
    statusCounts[status] = (statusCounts[status] ?? 0) + 1;
    // Keep a handful of distinct messages so memory stays bounded.
    if (error != null && (errors.containsKey(error) || errors.length < 5)) {
      errors[error] = (errors[error] ?? 0) + 1;
    }
  }
}

/// Everything a running engine reports to whoever shows it. Sent whole
/// from the background thread about four times a second; all of it is of
/// fixed size except [newEntries], which holds at most the last 200 calls.
class LoadSnapshot {
  bool running = false;
  bool stopping = false;
  bool done = false;
  String? error;
  String? logError;
  LatencyHistogram total = LatencyHistogram();
  List<StepCounts> steps = const [];
  int iterationsDone = 0;
  int activeUsers = 0;
  int plannedRequests = 0;
  int durationMs = 0;
  int elapsedMs = 0;
  bool untilStopped = false;
  DateTime? startedAt;
  List<int> perSecond = const [];
  List<int> errorsPerSecond = const [];
  int timelineStart = 0;
  List<String> logPaths = const [];
  int logCount = 0;
  int bodiesDropped = 0;
  int lateSumMs = 0;
  int lateBeats = 0;
  List<LoadLogEntry> newEntries = const [];

  /// One report for a run that several engines share, each with some of
  /// the users. [newEntries] is left empty: the caller gathers those as
  /// the reports arrive.
  static LoadSnapshot merge(List<LoadSnapshot> parts) {
    final m = LoadSnapshot()
      ..running = parts.any((p) => p.running && !p.done)
      ..stopping = parts.any((p) => p.stopping)
      ..done = parts.every((p) => p.done)
      ..error = parts.map((p) => p.error).nonNulls.firstOrNull
      ..logError = parts.map((p) => p.logError).nonNulls.firstOrNull
      ..untilStopped = parts.first.untilStopped
      ..startedAt = parts
          .map((p) => p.startedAt)
          .nonNulls
          .fold<DateTime?>(null, (a, b) => a == null || b.isBefore(a) ? b : a)
      ..logPaths = [for (final p in parts) ...p.logPaths];
    final steps = <StepCounts>[];
    final firstSecond = parts.map((p) => p.timelineStart).reduce(max);
    final seconds = <int>[];
    final errors = <int>[];
    for (final p in parts) {
      m.total.add(p.total);
      for (var i = 0; i < p.steps.length; i++) {
        if (steps.length <= i) steps.add(StepCounts());
        steps[i].add(p.steps[i]);
      }
      m
        ..iterationsDone += p.iterationsDone
        ..activeUsers += p.activeUsers
        ..plannedRequests += p.plannedRequests
        ..durationMs = max(m.durationMs, p.durationMs)
        ..elapsedMs = max(m.elapsedMs, p.elapsedMs)
        ..lateSumMs += p.lateSumMs
        ..lateBeats += p.lateBeats
        ..logCount += p.logCount
        ..bodiesDropped += p.bodiesDropped;
      for (var i = 0; i < p.perSecond.length; i++) {
        final at = p.timelineStart + i - firstSecond;
        if (at < 0) continue;
        while (seconds.length <= at) {
          seconds.add(0);
          errors.add(0);
        }
        seconds[at] += p.perSecond[i];
        errors[at] += p.errorsPerSecond[i];
      }
    }
    return m
      ..steps = steps
      ..perSecond = seconds
      ..errorsPerSecond = errors
      ..timelineStart = firstSecond;
  }
}

/// Runs a collection as N concurrent virtual users. Results are aggregated
/// into histograms and counters only, so memory is flat for any run length;
/// [onChange] is called at most ~4 times a second.
///
/// The engine has no Flutter in it: the app runs it on a background thread
/// (see `LoadTestService`), the command line runs it directly.
class LoadEngine {
  LoadEngine(this._settings, {this.logDir, this.onChange});

  /// Called when what the engine reports has changed.
  void Function()? onChange;

  void notifyListeners() => onChange?.call();

  static const _logDirPrefix = 'apiworkbench-load-';

  final AppSettings _settings;

  /// Where call logs are written. By default each run gets its own private
  /// folder in the system temp directory, removed with the log.
  final Directory? logDir;
  HttpService? _http;
  final String _runId = newId();
  bool _disposed = false;

  bool running = false;
  bool stopping = false;
  String? error;

  /// True from the moment [start] accepts a run until [running] is set:
  /// preparing the log takes a few awaits, and a second [start] during
  /// them must not begin a second run.
  bool _starting = false;
  bool _stopBeforeStart = false;

  LatencyHistogram _total = LatencyHistogram();
  LatencyHistogram get total => _total;
  List<StepStats> steps = [];
  int iterationsDone = 0;
  int activeUsers = 0;
  int plannedRequests = 0;
  int durationMs = 0;
  bool untilStopped = false;

  /// The last run's call log (null when logging was off). Kept until the
  /// next run or [dispose] so it can be exported after the run.
  LoadLog? log;
  String? logError;

  /// Masks credentials in what the last run recorded: its secret variable
  /// values, and (per step) the names its auth helpers use.
  Redactor redactor = Redactor.standard;
  List<Redactor> _stepRedactors = const [];
  DateTime? startedAt;
  LoadTestConfig? lastConfig;
  int _seq = 0;
  int _seqStride = 1;
  int _seqOffset = 0;

  /// Completed requests / failures per second (oldest first), last 120 s.
  final List<int> perSecond = [];
  final List<int> errorsPerSecond = [];
  static const timelineSeconds = 120;

  final _clock = Stopwatch();
  Timer? _ticker;
  Timer? _lagTimer;
  static const _beatMs = 50;

  /// Sum and count of how late the engine's own heartbeat fired.
  int lateSumMs = 0;
  int lateBeats = 0;

  /// About how long, on average, a finished response waited for this
  /// computer before its time was taken. A few milliseconds or more mean
  /// the computer running the test was the limit and the times shown are
  /// too high (by more than this figure: it only sees part of the wait).
  double get clientDelayMs => lateBeats == 0 ? 0 : lateSumMs / lateBeats;
  final Set<String> _activeTabs = {};

  int get elapsedMs => _mirroredElapsed ?? _clock.elapsedMilliseconds;
  int? _mirroredElapsed;
  int get passed => steps.fold(0, (s, x) => s + x.passed);
  int get failed => steps.fold(0, (s, x) => s + x.failed);
  double get requestsPerSecond =>
      elapsedMs <= 0 ? 0 : total.count * 1000 / elapsedMs;
  double get errorRate => total.count == 0 ? 0 : failed / total.count;

  /// 0–1 completion, or null when unknown.
  double? get progress {
    if (!running) return total.count == 0 ? 0 : 1;
    if (untilStopped) return null;
    if (plannedRequests > 0) return min(1, total.count / plannedRequests);
    if (durationMs > 0) return min(1, elapsedMs / durationMs);
    return null;
  }

  Future<void> start({
    required List<LoadStep> plan,
    required LoadTestConfig config,
    required Map<String, String> vars,

    /// Values of secret variables, masked in the log and every report.
    Set<String> secrets = const {},

    /// For a run shared by several engines: this one plays users
    /// [firstUser] to `firstUser + userCount - 1` of the run's users, and
    /// numbers its log entries [seqOffset] + 1, + 1 + [seqStride], …, so
    /// that the engines' numbers never meet.
    int firstUser = 1,
    int? userCount,
    int seqStride = 1,
    int seqOffset = 0,
  }) async {
    if (running || _starting || _disposed) return;
    _stopBeforeStart = false;
    _seqStride = seqStride;
    _seqOffset = seqOffset;
    final active = plan.where((s) => s.enabled).toList();
    error = active.isEmpty ? 'Enable at least one request.' : null;
    if (active.isEmpty) {
      notifyListeners();
      return;
    }

    _starting = true;
    try {
      // A dedicated client so a load run never disturbs open tabs (their
      // cancel tokens or connection pool).
      _http = HttpService()..configure(_settings);
      await log?.delete();
      log = null;
      logError = null;
      _mask(active, vars, secrets);
      if (config.recordLog) {
        try {
          final dir = logDir;
          if (dir == null) {
            // Logs hold URLs and response bodies: keep them in a folder
            // nobody else can open, and clear out what earlier runs left.
            // The sweep only removes folders untouched for a day, so it
            // runs in the background instead of holding up this run's
            // start.
            unawaited(
              removeStalePrivateDirs(
                _logDirPrefix,
                legacyNames: const ['apiworkbench-load'],
              ),
            );
          }
          log = await LoadLog.create(
            dir ?? await createPrivateDir(_logDirPrefix),
            config.bodies,
            removeDir: dir == null,
          );
        } catch (e) {
          logError = 'Request log is off: could not create it ($e).';
        }
      }
      if (_disposed) {
        _http?.dispose();
        _http = null;
        await log?.delete();
        return;
      }
      running = true;
    } finally {
      _starting = false;
    }
    final users = config.virtualUsers.clamp(1, LoadTestConfig.maxVirtualUsers);
    final mine = (userCount ?? users).clamp(0, users);
    _begin(active, config, vars, secrets, users: mine);
    if (_stopBeforeStart) stopping = true;
    _clock
      ..reset()
      ..start();
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!_disposed) notifyListeners();
    });
    // How late a timer fires tells how long a finished response waits
    // before this thread gets to it, which is added to every shown time.
    // A periodic timer keeps to its timetable: a beat that fires late is
    // followed by one that fires sooner. So lateness is measured against
    // the timetable, not against the previous beat.
    final beat = Stopwatch()..start();
    _lagTimer = Timer.periodic(const Duration(milliseconds: _beatMs), (t) {
      final late = beat.elapsedMilliseconds - t.tick * _beatMs;
      lateSumMs += late > 0 ? late : 0;
      lateBeats++;
    });
    notifyListeners();

    try {
      await Future.wait([
        for (var u = firstUser; u < firstUser + mine; u++)
          _user(u, users, active, config, vars),
      ]);
    } catch (e) {
      // Shown in place of the results, never a run that just ends.
      error = 'The load test stopped: $e';
    } finally {
      _clock.stop();
      _ticker?.cancel();
      _lagTimer?.cancel();
      _http?.dispose();
      _http = null;
      // Not awaited: readers of the log wait for the close themselves.
      unawaited(log?.close().catchError((_) {}));
      running = false;
      if (!_disposed) notifyListeners();
    }
  }

  void _mask(
    List<LoadStep> active,
    Map<String, String> vars,
    Set<String> secrets,
  ) {
    redactor = Redactor(secrets: secrets);
    _stepRedactors = [
      for (final s in active)
        redactor.withAuth(s.request.auth, vars).withAuth(s.auth, vars),
    ];
  }

  /// Resets the counters for a new run of [active].
  void _begin(
    List<LoadStep> active,
    LoadTestConfig config,
    Map<String, String> vars,
    Set<String> secrets, {
    int? users,
  }) {
    _mask(active, vars, secrets);
    startedAt = DateTime.now();
    lastConfig = config;
    _seq = 0;
    _sentEntries = 0;
    _mirroredElapsed = null;
    stopping = false;
    steps = [
      for (var i = 0; i < active.length; i++)
        StepStats(
          active[i].request,
          url: _stepRedactors[i].url(active[i].request.url),
        ),
    ];
    _total = LatencyHistogram();
    iterationsDone = 0;
    perSecond.clear();
    errorsPerSecond.clear();
    _timelineStart = 0;
    lateSumMs = 0;
    lateBeats = 0;
    users ??= config.virtualUsers.clamp(1, LoadTestConfig.maxVirtualUsers);
    untilStopped = config.untilStopped;
    durationMs = untilStopped ? 0 : max(0, config.durationSec) * 1000;
    plannedRequests = untilStopped || durationMs > 0
        ? 0
        : users * max<int>(1, config.iterations) * active.length;
  }

  bool _keepGoing(int iteration, LoadTestConfig c) {
    if (!running || stopping || _disposed) return false;
    if (untilStopped) return true;
    if (durationMs > 0) return elapsedMs < durationMs;
    return iteration < max(1, c.iterations);
  }

  Future<void> _user(
    int vu,
    int users,
    List<LoadStep> plan,
    LoadTestConfig c,
    Map<String, String> envVars,
  ) async {
    if (c.rampUpSec > 0 && users > 1) {
      await _sleep(c.rampUpSec * 1000 * (vu - 1) ~/ users);
    }
    activeUsers++;
    try {
      for (var it = 0; _keepGoing(it, c); it++) {
        final vars = {...envVars, 'vu': '$vu', 'iteration': '${it + 1}'};
        if (c.parallel) {
          await Future.wait([
            for (var i = 0; i < plan.length; i++)
              _execute(i, plan[i], vars, 'load-$_runId-$vu-$i', vu, it + 1),
          ]);
          await _sleep(c.thinkTimeMs);
        } else {
          for (var i = 0; i < plan.length; i++) {
            if (stopping) break;
            final ok = await _execute(
              i,
              plan[i],
              vars,
              'load-$_runId-$vu',
              vu,
              it + 1,
            );
            if (!ok && c.stopOnFailure) break;
            await _sleep(c.thinkTimeMs);
          }
        }
        iterationsDone++;
        // A step that fails before any network or file I/O (a URL with no
        // host, a missing upload file) completes without leaving the
        // microtask queue. With no think time the loop would then never
        // let timers, the UI or Stop run, so give them a turn here.
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      activeUsers--;
    }
  }

  Future<void> _sleep(int ms) async {
    if (ms <= 0) return;
    final end = elapsedMs + ms;
    while (!stopping && elapsedMs < end) {
      await Future<void>.delayed(
        Duration(milliseconds: min(200, end - elapsedMs)),
      );
    }
  }

  Future<bool> _execute(
    int index,
    LoadStep step,
    Map<String, String> vars,
    String tabId,
    int vu,
    int iteration,
  ) async {
    final http = _http;
    if (http == null) return false;
    final sentAt = DateTime.now();
    _activeTabs.add(tabId);
    // Not recorded to the console: a load test would flood it.
    ResponseData res;
    try {
      res = await http.send(
        step.request,
        vars,
        tabId: tabId,
        auth: step.auth,
        record: false,
        source: 'load',
        isCancelled: () => stopping,
      );
    } catch (e) {
      // Counted as a failed call with its reason, like any other error;
      // thrown on, it would end this user's loop without a word.
      res = ResponseData(
        error: 'The request could not be sent: $e',
        durationMs: DateTime.now().difference(sentAt).inMilliseconds,
      );
    }
    _activeTabs.remove(tabId);
    if (_disposed) return false;
    // A stop cancels in-flight requests; don't count those as failures.
    if (stopping && res.error != null) return false;

    // Contract checks are skipped here: a load test measures the server,
    // and checking every response against a spec would slow the test.
    final assertions = evaluateAssertions(
      step.request,
      res,
      context: _noContract,
    );
    final pass =
        res.error == null &&
        (AssertionResult.ranChecks(assertions).isNotEmpty
            ? assertions.every((a) => a.pass)
            : res.statusCode < 400);
    final mask = _stepRedactors[index];
    String? err = res.error;
    if (err == null && !pass) {
      final firstFail = assertions.where((a) => !a.pass).firstOrNull;
      err = firstFail != null
          ? 'Test failed: ${firstFail.assertion.kind.label} — ${firstFail.message}'
          : 'HTTP ${res.statusCode}';
    }
    // Mask before cutting, so a credential is never split into a piece the
    // mask no longer recognises.
    if (err != null) err = mask.text(err);
    if (err != null && err.length > 160) err = '${err.substring(0, 160)}…';

    steps[index]._record(res.statusCode, res.durationMs, pass, err);
    _total.record(res.durationMs);
    _bump(pass);
    final l = log;
    if (l != null) {
      final b = l.wantsBody(pass) && res.bodyBytes.isNotEmpty
          ? l.takeBody(res.bodyBytes)
          : (body: null, truncated: false);
      l.add(
        LoadLogEntry(
          seq: _seqOffset + 1 + (_seq++) * _seqStride,
          offsetMs: elapsedMs,
          startedAt: sentAt,
          vu: vu,
          iteration: iteration,
          step: index + 1,
          name: step.request.name,
          method: step.request.method,
          url: mask.url(res.finalUrl ?? step.request.url),
          status: res.statusCode,
          durationMs: res.durationMs,
          sizeBytes: res.sizeBytes,
          pass: pass,
          error: err,
          contentType: res.contentType,
          body: b.body == null ? null : mask.text(b.body!),
          bodyTruncated: b.truncated,
        ),
      );
    }
    if (pass && step.extract.isNotEmpty) _extract(step, res, vars);
    // The disk is behind: let it catch up before this user sends again.
    final wait = l?.drained;
    if (wait != null) await wait;
    return pass;
  }

  void _extract(LoadStep step, ResponseData res, Map<String, String> vars) {
    vars.addAll(captureValues(step.extract, res));
  }

  void _bump(bool pass) {
    final second = elapsedMs ~/ 1000;
    var offset = second - _timelineStart;
    while (perSecond.length <= offset) {
      perSecond.add(0);
      errorsPerSecond.add(0);
    }
    perSecond[offset]++;
    if (!pass) errorsPerSecond[offset]++;
    final excess = perSecond.length - timelineSeconds;
    if (excess > 0) {
      perSecond.removeRange(0, excess);
      errorsPerSecond.removeRange(0, excess);
      _timelineStart += excess;
      offset -= excess;
    }
  }

  /// Run-relative second that `perSecond[0]` represents.
  int get timelineStart => _timelineStart;
  int _timelineStart = 0;

  /// Lets in-flight requests be cancelled and stops new ones from starting.
  void stop() {
    if (_starting) {
      // Asked while the run is still being set up: stop it as soon as it
      // is, instead of forgetting the request.
      _stopBeforeStart = true;
      return;
    }
    if (!running || stopping) return;
    stopping = true;
    for (final id in _activeTabs.toList()) {
      _http?.cancel(id);
    }
    notifyListeners();
  }

  void dispose({bool deleteLog = true}) {
    stop();
    _disposed = true;
    _ticker?.cancel();
    // The run's own finally closes the file; deleting here drops it.
    if (deleteLog) log?.delete();
  }

  // ---- reporting across threads ----

  int _sentEntries = 0;

  /// What the engine reports now. [newEntries] are the calls logged since
  /// the last snapshot (the newest 200 at most).
  LoadSnapshot snapshot({bool done = false}) {
    final l = log;
    final fresh = l == null ? 0 : min(l.count - _sentEntries, l.recent.length);
    final s = LoadSnapshot()
      ..running = running
      ..stopping = stopping
      ..done = done
      ..error = error
      ..logError = logError
      ..total = _total
      ..steps = [for (final st in steps) st.counts]
      ..iterationsDone = iterationsDone
      ..activeUsers = activeUsers
      ..plannedRequests = plannedRequests
      ..durationMs = durationMs
      ..elapsedMs = elapsedMs
      ..untilStopped = untilStopped
      ..startedAt = startedAt
      ..perSecond = perSecond
      ..errorsPerSecond = errorsPerSecond
      ..timelineStart = _timelineStart
      ..logPaths = [if (l != null) l.file.path]
      ..logCount = l?.count ?? 0
      ..bodiesDropped = l?.bodiesDropped ?? 0
      ..lateSumMs = lateSumMs
      ..lateBeats = lateBeats
      ..newEntries = l == null || fresh <= 0
          ? const []
          : l.recent.sublist(l.recent.length - fresh);
    _sentEntries = l?.count ?? 0;
    return s;
  }

  /// Makes this engine, which is not running anything itself, show a run
  /// that is going on in another thread: the same steps, masks and
  /// settings as [start] would set up.
  void mirror(
    List<LoadStep> active,
    LoadTestConfig config,
    Map<String, String> vars,
    Set<String> secrets,
  ) {
    _begin(active, config, vars, secrets);
    log = null;
    logError = null;
    error = null;
    running = true;
    _mirroredElapsed = 0;
  }

  /// Takes over what the engine in the other thread reported.
  void apply(LoadSnapshot s, {required BodyCapture capture}) {
    running = s.running && !s.done;
    stopping = s.stopping;
    error = s.error;
    logError = s.logError;
    _total = s.total;
    for (var i = 0; i < steps.length && i < s.steps.length; i++) {
      steps[i].counts = s.steps[i];
    }
    iterationsDone = s.iterationsDone;
    activeUsers = s.activeUsers;
    plannedRequests = s.plannedRequests;
    durationMs = s.durationMs;
    _mirroredElapsed = s.elapsedMs;
    untilStopped = s.untilStopped;
    startedAt = s.startedAt ?? startedAt;
    perSecond
      ..clear()
      ..addAll(s.perSecond);
    errorsPerSecond
      ..clear()
      ..addAll(s.errorsPerSecond);
    _timelineStart = s.timelineStart;
    lateSumMs = s.lateSumMs;
    lateBeats = s.lateBeats;
    if (s.logPaths.isNotEmpty) {
      final l = log ??= LoadLog.reader(
        [for (final p in s.logPaths) File(p)],
        capture,
        removeDirs: logDir == null,
      );
      l.setFiles([
        for (final p in s.logPaths) File(p),
      ], removeDirs: logDir == null);
      l.count = s.logCount;
      l.bodiesDropped = s.bodiesDropped;
      l.recent.addAll(s.newEntries);
      final excess = l.recent.length - LoadLog.recentLimit;
      if (excess > 0) l.recent.removeRange(0, excess);
    }
  }
}
