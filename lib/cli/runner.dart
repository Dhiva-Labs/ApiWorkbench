import 'dart:async';

import '../models/models.dart';
import '../services/assertions.dart' show checkName;
import '../services/auth/auth.dart' show resolveAuth;
import '../services/console_events.dart';
import '../services/contract_check.dart';
import '../services/executor.dart';
import '../services/http_service.dart';
import '../services/redact.dart';
import '../services/scripting/script_engine.dart';
import '../services/var_scopes.dart';
import 'loader.dart';
import 'report.dart';

/// How a run is paced and when it stops.
class RunSettings {
  const RunSettings({
    this.iterationCount,
    this.delay = Duration.zero,
    this.timeout,
    this.bail = false,
  });

  /// Null: one iteration per data row, or a single one without data.
  final int? iterationCount;

  /// Wait after each request.
  final Duration delay;

  /// Longest a request may take (null: the HTTP service's own limits).
  final Duration? timeout;

  /// Stop at the first failed request.
  final bool bail;
}

/// Runs a collection like the app's collection runner (the same executor,
/// variable scopes, data rows and `setNextRequest`), without Flutter.
class CliRunner {
  CliRunner(
    this.http, {
    this.engine,
    this.secrets = const {},
    this.contract,
    this.checkContract = false,
    this.stepLimit = maxStepsPerPass,
  }) : _redactor = Redactor(secrets: secrets),
       _secretsSeen = {...secrets};

  final HttpService http;
  final ScriptEngine? engine;

  /// The spec of `--openapi` (or why there is none) for "Matches the
  /// OpenAPI spec" checks; with [checkContract] (`--contract`) every
  /// request gets that check.
  final ContractSpec? contract;
  final bool checkContract;

  /// Values of secret variables when the run starts, masked in everything
  /// the run reports. Values they get during the run are added as they
  /// appear (see [_learnSecrets]).
  final Set<String> secrets;
  Redactor _redactor;
  final Set<String> _secretsSeen;

  /// Requests allowed per pass, so a setNextRequest loop cannot run forever.
  static const maxStepsPerPass = 10000;

  /// The limit this runner uses ([maxStepsPerPass] unless a test lowers it).
  final int stepLimit;
  static const _tabId = 'cli-run';

  Future<RunReport> run(
    LoadedRun input,
    RunSettings settings, {
    void Function(int iteration, int count)? onIteration,
    void Function(StepResult step)? onStep,
    List<String> warnings = const [],
  }) async {
    final executor = RequestExecutor(http, engine: engine);
    final scopes = VarScopes(
      globals: input.globals,
      collection: input.collection.variables,
      environment: input.environment,
    );
    final requests = input.requests;
    final data = input.data;
    final iterations =
        settings.iterationCount ?? (data.isEmpty ? 1 : data.length);
    final steps = <StepResult>[];
    final startedAt = DateTime.now();
    final clock = Stopwatch()..start();
    var bailed = false;

    passes:
    for (var iteration = 1; iteration <= iterations; iteration++) {
      // This iteration's data row sits above the environment; rows cycle
      // when more iterations than rows are asked for.
      scopes.data
        ..clear()
        ..addAll(data.isEmpty ? const {} : data[(iteration - 1) % data.length]);
      onIteration?.call(iteration, iterations);

      var index = 0;
      var jumps = 0;
      while (index < requests.length && jumps++ < stepLimit) {
        final req = requests[index];
        final vars = scopes.resolve();
        final fallbackUrl = substituteVars(req.url, vars);
        var timedOut = false;
        Timer? timer;
        final limit = settings.timeout;
        if (limit != null) {
          timer = Timer(limit, () {
            timedOut = true;
            http.cancel(_tabId);
            http.cancel('$_tabId-script');
            executor.cancelFlow(_tabId, _timedOut(limit));
          });
        }
        final ExecResult exec;
        try {
          exec = await executor.execute(
            req,
            ExecContext(
              scopes: scopes,
              collection: input.collection,
              tabId: _tabId,
              source: 'cli',
              iteration: iteration - 1,
              iterationCount: iterations,
              record: false,
              contract: contract,
              checkContract: checkContract,
            ),
          );
        } finally {
          timer?.cancel();
        }
        // A script or a capture may just have given a secret variable a new
        // value (a token from a login, say), which this step already shows.
        _learnSecrets(input);
        final step = _step(
          req,
          exec,
          iteration,
          fallbackUrl,
          timedOut ? limit : null,
          // The request's auth helper may add a credential to the URL under
          // a name of the user's choosing.
          _redactor.withAuth(resolveAuth(req, input.collection), vars),
        );
        steps.add(step);
        onStep?.call(step);

        if (settings.bail && !step.pass) {
          bailed = true;
          break passes;
        }
        if (settings.delay > Duration.zero) {
          await Future<void>.delayed(settings.delay);
        }
        index = _nextIndex(requests, index, exec.next);
      }
      if (index < requests.length) {
        // The limit ended the pass, not the end of the list: a
        // setNextRequest loop (polling for a state that never came, say)
        // that would otherwise look like a finished, passing run.
        final next = requests[index];
        final step = _loopStopped(
          next,
          iteration,
          substituteVars(next.url, scopes.resolve()),
        );
        steps.add(step);
        onStep?.call(step);
        if (settings.bail) {
          bailed = true;
          break passes;
        }
      }
    }
    clock.stop();
    return RunReport(
      collectionId: input.collection.id,
      collectionName: input.collection.name,
      environmentName: input.environmentName,
      startedAt: startedAt,
      durationMs: clock.elapsedMilliseconds,
      iterationsPlanned: iterations,
      steps: steps,
      bailed: bailed,
      warnings: warnings,
    );
  }

  /// Adds the values the secret variables hold now to what the reports
  /// mask. Values are never dropped: one that was replaced can still be in
  /// a later response.
  void _learnSecrets(LoadedRun input) {
    final now = secretValues([
      input.globals,
      input.collection.variables,
      ?input.environment,
    ]);
    if (_secretsSeen.containsAll(now)) return;
    _secretsSeen.addAll(now);
    _redactor = Redactor(secrets: _secretsSeen);
  }

  /// The failed step that stands for a pass cut short by [stepLimit]: [next]
  /// is the request that was due when the limit was reached.
  StepResult _loopStopped(RequestModel next, int iteration, String url) =>
      StepResult(
        iteration: iteration,
        id: next.id,
        name: next.name,
        folder: next.folder,
        method: next.kind == RequestKind.http
            ? next.method.toUpperCase()
            : next.kind.badge,
        url: _redactor.url(url),
        at: DateTime.now(),
        error:
            'Stopped this iteration after $stepLimit requests, the most one '
            'iteration may send, before the end of the collection. A '
            'setNextRequest loop that never ends does this. This request '
            'and the ones after it were not sent.',
      );

  /// Everything a report shows passes through [mask]: secret variable values
  /// (also URL-encoded), credential query parameters, and credential headers
  /// such as Authorization and Set-Cookie.
  StepResult _step(
    RequestModel req,
    ExecResult exec,
    int iteration,
    String fallbackUrl,
    Duration? timedOut,
    Redactor mask,
  ) {
    String m(String s) => mask.text(s);
    final res = exec.response;
    String? error = res.error;
    if (timedOut != null && error != null) error = _timedOut(timedOut);
    final text = res.error == null && !exec.skipped ? res.bodyText : null;
    final limit = StepResult.bodyLimit;
    final truncated = text != null && text.length > limit;
    return StepResult(
      iteration: iteration,
      id: req.id,
      name: req.name,
      folder: req.folder,
      method: req.kind == RequestKind.http
          ? req.method.toUpperCase()
          : req.kind.badge,
      url: mask.url(res.finalUrl ?? fallbackUrl),
      at: DateTime.now(),
      status: res.statusCode,
      statusMessage: res.statusMessage,
      durationMs: res.durationMs,
      sizeBytes: res.sizeBytes,
      headers: mask.headers(res.headers),
      body: text == null
          ? null
          : m(truncated ? text.substring(0, limit) : text),
      bodyTruncated: truncated,
      error: error == null ? null : m(error),
      assertions: [
        for (final a in exec.assertions)
          CheckOutcome(
            m(checkName(a.assertion)),
            a.pass,
            m(a.message),
            skipped: a.skipped,
            details: [for (final d in a.detailLines) m(d)],
          ),
      ],
      tests: [
        for (final t in exec.scriptTests)
          CheckOutcome(m(t.name), t.pass, m(t.error ?? '')),
      ],
      scriptError: exec.scriptError == null ? null : m(exec.scriptError!),
      skipped: exec.skipped,
      skipReason: exec.skipReason,
      logs: [
        for (final l in exec.logs)
          ConsoleLine(l.level, m(l.message), at: l.at, source: l.source),
      ],
      flow: exec.flow == null ? null : _flow(exec.flow!, mask),
    );
  }

  static final _wsUrl = RegExp(
    r'''wss?://[^\s"'<>\\]+''',
    caseSensitive: false,
  );

  static String _timedOut(Duration d) =>
      'The request timed out after ${d.inMilliseconds} ms.';

  /// A flow as reports show it: step messages and transcript masked, each
  /// message and the transcript cut to size.
  static FlowReport _flow(FlowResult f, Redactor mask) {
    // Redactor.text masks http(s) URLs inside text; WebSocket URLs (in
    // "Connecting to ws://..." notes) get the same treatment here.
    String m(String s) =>
        mask.text(s).replaceAllMapped(_wsUrl, (x) => mask.url(x[0]!));
    const limit = FlowReport.transcriptLimit;
    final all = f.transcript;
    final kept = all.length > limit ? all.sublist(0, limit) : all;
    String clipped(String s) => s.length > TranscriptLine.textLimit
        ? '${s.substring(0, TranscriptLine.textLimit)}...'
        : s;
    return FlowReport(
      kind: f.kind.name,
      opened: f.opened,
      summary: f.summary,
      status: f.status == null ? null : m('${f.status}'),
      steps: [
        for (final s in f.steps)
          FlowStepOutcome(
            s.index + 1,
            m(s.label),
            s.state.name,
            m(s.message),
            durationMs: s.durationMs,
            implicit: s.implicit,
          ),
      ],
      transcript: [
        for (final t in kept)
          TranscriptLine(
            t.direction.name,
            // Masked before cutting, so a secret is never half shown.
            clipped(m(t.data)),
            at: t.time,
            event: t.event == null ? null : m(t.event!),
            size: t.size,
            error: t.error,
          ),
      ],
      omitted: all.length - kept.length + f.dropped,
    );
  }

  /// Index of the request after [current]: the one named (or with the id)
  /// in [next], past the end for `setNextRequest(null)` or an unknown name.
  static int _nextIndex(
    List<RequestModel> requests,
    int current,
    NextRequest? next,
  ) {
    if (next == null) return current + 1;
    if (next.stop) return requests.length;
    final byName = requests.indexWhere((r) => r.name == next.nameOrId);
    if (byName >= 0) return byName;
    final byId = requests.indexWhere((r) => r.id == next.nameOrId);
    return byId >= 0 ? byId : requests.length;
  }
}
