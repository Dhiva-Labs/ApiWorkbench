import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import 'http_service.dart';
import 'load_engine.dart';
import 'load_log.dart';
import 'redact.dart';

export 'load_engine.dart';
export 'load_log.dart';

/// The app's load test. The work is done by a [LoadEngine]; by default it
/// runs on a background thread, so the screen stays smooth and the times
/// it measures are not held up by drawing. This class shows that engine's
/// progress to the screen and the reports.
///
/// Requests take the same path as a normal send ([HttpService]) on either
/// thread, with the same settings: proxy, certificates, HTTP version,
/// auth and variables behave alike.
class LoadTestService extends ChangeNotifier {
  LoadTestService(this._settings, {this.logDir, bool? background})
    : _background = background ?? backgroundByDefault {
    _engine = LoadEngine(_settings, logDir: logDir, onChange: _changed);
  }

  /// Whether new services run their engine on a background thread. Tests
  /// that drive a fake clock switch it off.
  static bool backgroundByDefault = true;

  final AppSettings _settings;
  final Directory? logDir;
  final bool _background;
  late final LoadEngine _engine;
  bool _disposed = false;

  final List<Isolate> _isolates = [];
  final List<SendPort> _commands = [];
  ReceivePort? _port;

  /// How many background threads share a run of [users] users: one for
  /// every 50 users, at most four, and never more than half the
  /// processors, so the app and the rest of the machine keep theirs.
  static int threadsFor(int users) {
    final byUsers = (users / 50).ceil();
    final byMachine = (Platform.numberOfProcessors ~/ 2).clamp(1, 4);
    return byUsers.clamp(1, byMachine);
  }

  /// Threads the last background run used.
  int get threads => _threads;
  int _threads = 0;

  /// Background threads of the last run that have not ended yet; 0 once
  /// a run is over.
  int get threadsLeft => _threadsLeft;
  int _threadsLeft = 0;
  Completer<void>? _finished;
  bool _stopAsked = false;

  /// HTTP/3 on Android, iOS and macOS goes through the platform's own
  /// network stack, which a plugin provides and a background thread
  /// cannot reach. Those runs stay on the main thread, as before.
  bool get _mustStayOnMainThread =>
      _settings.httpVersion == HttpVersionPref.v3 &&
      (Platform.isAndroid || Platform.isIOS || Platform.isMacOS);

  /// True when the last run was started on a background thread.
  bool get ranInBackground => _ranInBackground;
  bool _ranInBackground = false;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  // ---- what the screen and the reports read ----

  bool get running => _engine.running;
  bool get stopping => _engine.stopping || (_stopAsked && _engine.running);
  String? get error => _engine.error;
  String? get logError => _engine.logError;
  LatencyHistogram get total => _engine.total;
  List<StepStats> get steps => _engine.steps;
  int get iterationsDone => _engine.iterationsDone;
  int get activeUsers => _engine.activeUsers;
  int get plannedRequests => _engine.plannedRequests;
  int get durationMs => _engine.durationMs;
  bool get untilStopped => _engine.untilStopped;
  LoadLog? get log => _engine.log;
  Redactor get redactor => _engine.redactor;
  DateTime? get startedAt => _engine.startedAt;
  LoadTestConfig? get lastConfig => _engine.lastConfig;
  List<int> get perSecond => _engine.perSecond;
  List<int> get errorsPerSecond => _engine.errorsPerSecond;
  int get timelineStart => _engine.timelineStart;
  int get elapsedMs => _engine.elapsedMs;
  int get passed => _engine.passed;
  int get failed => _engine.failed;
  double get requestsPerSecond => _engine.requestsPerSecond;
  double get errorRate => _engine.errorRate;
  double? get progress => _engine.progress;

  /// See [LoadEngine.clientDelayMs].
  double get clientDelayMs => _engine.clientDelayMs;

  /// From this delay on, the screen says that this computer was the limit.
  static const clientLimitMs = 5.0;

  static const timelineSeconds = LoadEngine.timelineSeconds;

  Future<void> start({
    required List<LoadStep> plan,
    required LoadTestConfig config,
    required Map<String, String> vars,

    /// Values of secret variables, masked in the log and every report.
    Set<String> secrets = const {},
  }) async {
    if (running || _disposed || _finished != null) return;
    if (!_background || _mustStayOnMainThread) {
      _ranInBackground = false;
      return _engine.start(
        plan: plan,
        config: config,
        vars: vars,
        secrets: secrets,
      );
    }
    final active = plan.where((s) => s.enabled).toList();
    if (active.isEmpty) {
      // The engine words the error.
      return _engine.start(
        plan: plan,
        config: config,
        vars: vars,
        secrets: secrets,
      );
    }

    _ranInBackground = true;
    _stopAsked = false;
    final finished = _finished = Completer<void>();
    // The last run's log belongs to this side: remove it before the next.
    await _engine.log?.delete();
    if (_disposed) {
      _finished = null;
      return;
    }
    _engine.mirror(active, config, vars, secrets);
    notifyListeners();

    final users = config.virtualUsers.clamp(1, LoadTestConfig.maxVirtualUsers);
    final threads = _threads = _threadsLeft = threadsFor(users);
    final latest = List<LoadSnapshot?>.filled(threads, null);
    final fresh = <LoadLogEntry>[];
    final port = _port = ReceivePort();
    void end([String? failure]) {
      if (failure != null) {
        for (final c in _commands) {
          c.send('stop');
        }
        _engine
          ..error = failure
          ..running = false;
      }
      port.close();
      _port = null;
      _commands.clear();
      _isolates.clear();
      _finished = null;
      if (!finished.isCompleted) finished.complete();
      _changed();
    }

    var exited = 0;
    Timer? lastWords;
    void show() {
      final got = latest.nonNulls.toList();
      if (got.isEmpty) return;
      final all = LoadSnapshot.merge(got);
      // Calls from different threads, by the time they finished.
      fresh.sort((a, b) => a.offsetMs.compareTo(b.offsetMs));
      all.newEntries = fresh.toList();
      fresh.clear();
      // Not over until every thread has sent its last report.
      final done = got.length == threads && all.done;
      all
        ..done = done
        // Still "running" until the threads themselves are gone, so that
        // a finished run has left none behind.
        ..running = !(done && exited >= threads);
      _engine.apply(all, capture: config.bodies);
      if (done && exited >= threads) {
        end();
      } else {
        if (done && lastWords == null) {
          // The threads end right after their last report. One that does
          // not is ended from here.
          lastWords = Timer(const Duration(seconds: 2), () {
            for (final i in _isolates.toList()) {
              i.kill(priority: Isolate.immediate);
            }
          });
        }
        _changed();
      }
    }

    port.listen((message) {
      if (message is SendPort) {
        _commands.add(message);
        if (_stopAsked) message.send('stop');
      } else if (message is (int, LoadSnapshot)) {
        final (index, snapshot) = message;
        fresh.addAll(snapshot.newEntries);
        final excess = fresh.length - LoadLog.recentLimit;
        if (excess > 0) fresh.removeRange(0, excess);
        snapshot.newEntries = const [];
        latest[index] = snapshot;
        show();
      } else if (message is List) {
        // An uncaught error in a background thread: [error, stack].
        if (!finished.isCompleted) {
          end('The load test stopped: ${message.first}');
        }
      } else if (message == null) {
        // A thread ended. When all have, the run is over: normally with
        // every last report in, otherwise it cannot finish by itself.
        _threadsLeft = threads - ++exited;
        if (exited >= threads && !finished.isCompleted) {
          lastWords?.cancel();
          if (latest.every((s) => s != null && s.done)) {
            show();
          } else {
            end('The load test stopped unexpectedly.');
          }
        }
      }
    });
    try {
      var first = 1;
      for (var i = 0; i < threads; i++) {
        final count = users ~/ threads + (i < users % threads ? 1 : 0);
        _isolates.add(
          await Isolate.spawn(
            _runInBackground,
            _Job(
              port.sendPort,
              i,
              _settings,
              active,
              config,
              vars,
              secrets,
              logDir?.path,
              first,
              count,
              threads,
            ),
            onError: port.sendPort,
            onExit: port.sendPort,
            debugName: 'load test ${i + 1}',
          ),
        );
        first += count;
      }
    } catch (e) {
      end('The load test could not start: $e');
    }
    return finished.future;
  }

  /// Lets in-flight requests be cancelled and stops new ones from starting.
  void stop() {
    if (!_ranInBackground || _finished == null) {
      _engine.stop();
      return;
    }
    if (_stopAsked) return;
    _stopAsked = true;
    for (final c in _commands) {
      c.send('stop');
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_finished != null) {
      // The thread closes its log before it ends; the file is removed
      // once it has.
      final done = _finished!.future;
      for (final c in _commands) {
        c.send('stop');
      }
      _stopAsked = true;
      final log = _engine.log;
      unawaited(
        done
            .timeout(const Duration(seconds: 5))
            .catchError((_) {})
            .whenComplete(() {
              for (final i in _isolates.toList()) {
                i.kill(priority: Isolate.immediate);
              }
              _port?.close();
              (_engine.log ?? log)?.delete();
            }),
      );
      _engine.dispose(deleteLog: false);
    } else {
      _engine.dispose();
    }
    super.dispose();
  }
}

class _Job {
  _Job(
    this.reply,
    this.index,
    this.settings,
    this.plan,
    this.config,
    this.vars,
    this.secrets,
    this.logDir,
    this.firstUser,
    this.userCount,
    this.threads,
  );
  final SendPort reply;
  final int index;
  final int firstUser;
  final int userCount;
  final int threads;
  final AppSettings settings;
  final List<LoadStep> plan;
  final LoadTestConfig config;
  final Map<String, String> vars;
  final Set<String> secrets;
  final String? logDir;
}

/// The background thread: runs one engine and reports about four times a
/// second, then once more when the run and its log are finished.
Future<void> _runInBackground(_Job job) async {
  final commands = ReceivePort();
  late final LoadEngine engine;
  var started = false;
  engine = LoadEngine(
    job.settings,
    logDir: job.logDir == null ? null : Directory(job.logDir!),
    onChange: () {
      // Before the run is set up there is nothing to show yet.
      if (started && engine.running) {
        job.reply.send((job.index, engine.snapshot()));
      }
    },
  );
  commands.listen((m) {
    if (m == 'stop') engine.stop();
  });
  job.reply.send(commands.sendPort);
  started = true;
  await engine.start(
    plan: job.plan,
    config: job.config,
    vars: job.vars,
    secrets: job.secrets,
    firstUser: job.firstUser,
    userCount: job.userCount,
    seqStride: job.threads,
    seqOffset: job.index,
  );
  // Every line must be in the file before the other side reads it.
  await engine.log?.close();
  job.reply.send((job.index, engine.snapshot(done: true)));
  commands.close();
  engine.dispose(deleteLog: false);
}
