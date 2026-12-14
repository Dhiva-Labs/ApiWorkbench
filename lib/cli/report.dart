import '../services/console_events.dart';

/// One declarative assertion or one `pm.test`, with its outcome.
class CheckOutcome {
  const CheckOutcome(
    this.name,
    this.pass,
    this.message, {
    this.skipped = false,
    this.details = const [],
  });

  /// "Status equals", "JSON field equals data.id", or the test's name.
  final String name;

  /// True for a skipped check too, which never fails a run.
  final bool pass;

  /// Neither passed nor failed: a contract check without a spec, or
  /// `pm.test.skip`. [message] says why.
  final bool skipped;

  /// Why it failed or what it found; may be empty.
  final String message;

  /// The first problems a schema or contract check found, and how many
  /// more there are.
  final List<String> details;

  /// [message] with [details] under it, one per line.
  String get fullMessage =>
      details.isEmpty ? message : [message, ...details].join('\n');
}

/// One step of a WebSocket, SSE or gRPC flow, with its outcome.
class FlowStepOutcome {
  const FlowStepOutcome(
    this.number,
    this.name,
    this.state,
    this.message, {
    this.durationMs = 0,
    this.implicit = false,
  });

  /// 1-based position in the flow.
  final int number;

  /// `Send "hello"`, `Expect JSON type = "ready"`, ...
  final String name;

  /// `passed`, `failed` or `notRun` (an earlier step failed).
  final String state;
  final String message;
  final int durationMs;

  /// Added by the runner (gRPC's end-of-call status check).
  final bool implicit;

  bool get pass => state == 'passed';
  bool get ran => state != 'notRun';

  /// "Step 2: Expect ..." as lists and JUnit show it.
  String get title => implicit ? name : 'Step $number: $name';
}

/// One line of a flow's transcript, masked and shortened for reports.
class TranscriptLine {
  const TranscriptLine(
    this.direction,
    this.text, {
    required this.at,
    this.event,
    this.size = 0,
    this.error = false,
  });

  /// `sent`, `received` or `system`.
  final String direction;
  final String text;
  final DateTime at;

  /// The SSE event name.
  final String? event;
  final int size;
  final bool error;

  /// Characters of one message kept in reports.
  static const textLimit = 2000;
}

/// What a WebSocket, SSE or gRPC request did in a run.
class FlowReport {
  const FlowReport({
    required this.kind,
    required this.opened,
    required this.summary,
    required this.steps,
    required this.transcript,
    this.omitted = 0,
    this.status,
  });

  /// The request kind's name, such as `websocket`.
  final String kind;
  final bool opened;

  /// "3/3 steps passed", "connected, 2 messages received".
  final String summary;
  final List<FlowStepOutcome> steps;
  final List<TranscriptLine> transcript;

  /// Transcript lines left out of the report.
  final int omitted;

  /// How a gRPC call ended ("0 OK").
  final String? status;

  /// Transcript lines kept per request.
  static const transcriptLimit = 200;
}

/// What went wrong in a step, for the failures list and the JUnit file.
class Failure {
  const Failure(this.type, this.message, {this.detail = ''});

  /// RequestError, ScriptError, AssertionError, TestError, StepError or
  /// StatusError.
  final String type;
  final String message;
  final String detail;
}

/// One request sent in one iteration.
class StepResult {
  StepResult({
    required this.iteration,
    required this.id,
    required this.name,
    required this.folder,
    required this.method,
    required this.url,
    required this.at,
    this.status = 0,
    this.statusMessage = '',
    this.durationMs = 0,
    this.sizeBytes = 0,
    this.headers = const {},
    this.body,
    this.bodyTruncated = false,
    this.error,
    this.assertions = const [],
    this.tests = const [],
    this.scriptError,
    this.skipped = false,
    this.skipReason,
    this.logs = const [],
    this.flow,
  });

  /// 1-based.
  final int iteration;
  final String id;
  final String name;

  /// Folder path ('' at the top).
  final String folder;
  final String method;
  final String url;
  final DateTime at;
  final int status;
  final String statusMessage;
  final int durationMs;
  final int sizeBytes;
  final Map<String, List<String>> headers;

  /// Response text, up to [bodyLimit] characters; null when none came back.
  final String? body;
  final bool bodyTruncated;

  /// No response: network error, timeout, a request that cannot be built, or
  /// a pre-request script that failed.
  final String? error;
  final List<CheckOutcome> assertions;
  final List<CheckOutcome> tests;
  final String? scriptError;
  final bool skipped;

  /// Why the request was skipped, when not by a pre-request script
  /// (Socket.IO and MQTT requests).
  final String? skipReason;
  final List<ConsoleLine> logs;

  /// The steps and transcript of a WebSocket, SSE or gRPC request.
  final FlowReport? flow;

  /// Response text kept per step in the reports.
  static const bodyLimit = 1024 * 1024;

  bool get hasResponse => error == null && !skipped;

  /// Why the request was skipped, as a sentence.
  String get skipText => skipReason ?? 'Skipped by a pre-request script.';

  /// Same rule as the app's runner: no transport or script error, every
  /// check passed, and with no checks a status below 400. A flow passes
  /// when every step and test passed.
  bool get pass {
    if (skipped) return true;
    if (error != null || scriptError != null) return false;
    final f = flow;
    if (f != null) {
      return f.steps.every((s) => s.pass) && tests.every((t) => t.pass);
    }
    // Skipped assertions (a contract check without a spec) do not count.
    if (assertions.every((a) => a.skipped) && tests.isEmpty) {
      return status < 400;
    }
    return assertions.every((a) => a.pass) && tests.every((t) => t.pass);
  }

  /// What failed, in the order a reader wants it.
  List<Failure> get failures {
    if (pass) return const [];
    final out = <Failure>[];
    if (error != null) out.add(Failure('RequestError', error!));
    if (scriptError != null && !(error ?? '').contains(scriptError!)) {
      out.add(Failure('ScriptError', scriptError!));
    }
    for (final a in assertions.where((a) => !a.pass)) {
      out.add(Failure('AssertionError', a.name, detail: a.fullMessage));
    }
    for (final f in flow?.steps ?? const <FlowStepOutcome>[]) {
      if (f.state == 'failed') {
        out.add(Failure('StepError', f.title, detail: f.message));
      }
    }
    for (final t in tests.where((t) => !t.pass)) {
      out.add(Failure('TestError', t.name, detail: t.message));
    }
    if (out.isEmpty && flow == null) {
      final shown = '$status $statusMessage'.trim();
      out.add(
        Failure(
          'StatusError',
          'The status was $shown and the request has no tests.',
        ),
      );
    }
    return out;
  }
}

/// A finished run: the steps and the numbers reporters show.
class RunReport {
  RunReport({
    required this.collectionId,
    required this.collectionName,
    required this.environmentName,
    required this.startedAt,
    required this.durationMs,
    required this.iterationsPlanned,
    required this.steps,
    required this.bailed,
    this.warnings = const [],
  });

  final String collectionId;
  final String collectionName;
  final String? environmentName;
  final DateTime startedAt;
  final int durationMs;
  final int iterationsPlanned;
  final List<StepResult> steps;

  /// The run stopped early because `--bail` met a failure.
  final bool bailed;
  final List<String> warnings;

  /// Iterations that sent at least one request.
  int get iterationsRun => steps.map((s) => s.iteration).toSet().length;

  int get iterationsFailed =>
      steps.where((s) => !s.pass).map((s) => s.iteration).toSet().length;

  /// Requests that were sent (skipped ones are not).
  List<StepResult> get sent => [
    for (final s in steps)
      if (!s.skipped) s,
  ];

  int get requestsFailed => sent.where((s) => !s.pass).length;

  int get testsTotal => steps.fold(0, (n, s) => n + s.tests.length);
  int get testsFailed =>
      steps.fold(0, (n, s) => n + s.tests.where((t) => !t.pass).length);

  /// Flow steps that ran (an earlier failure leaves the rest not run).
  int get flowStepsTotal => steps.fold(
    0,
    (n, s) => n + (s.flow?.steps.where((f) => f.ran).length ?? 0),
  );
  int get flowStepsFailed => steps.fold(
    0,
    (n, s) => n + (s.flow?.steps.where((f) => f.state == 'failed').length ?? 0),
  );

  /// Whether any request of the run was a flow.
  bool get hasFlows => steps.any((s) => s.flow != null);

  /// Assertions that ran: skipped ones (a contract check without a spec)
  /// are counted apart, in [assertionsSkipped].
  int get assertionsTotal =>
      steps.fold(0, (n, s) => n + s.assertions.where((a) => !a.skipped).length);
  int get assertionsFailed =>
      steps.fold(0, (n, s) => n + s.assertions.where((a) => !a.pass).length);

  /// Assertions that could not run (a contract check without a spec).
  int get assertionsSkipped =>
      steps.fold(0, (n, s) => n + s.assertions.where((a) => a.skipped).length);

  int get receivedBytes => steps.fold(0, (n, s) => n + s.sizeBytes);

  /// Response times of the HTTP requests that got a response (a stream
  /// has no single response time).
  List<int> get _times => [
    for (final s in sent)
      if (s.hasResponse && s.flow == null) s.durationMs,
  ];

  /// HTTP requests with a response time.
  int get timedRequests => _times.length;

  int get avgMs =>
      _times.isEmpty ? 0 : _times.reduce((a, b) => a + b) ~/ _times.length;
  int get minMs => _times.isEmpty ? 0 : _times.reduce((a, b) => a < b ? a : b);
  int get maxMs => _times.isEmpty ? 0 : _times.reduce((a, b) => a > b ? a : b);

  /// The run passed when no step failed.
  bool get passed => steps.every((s) => s.pass);

  /// 0 when everything passed, 1 when something failed.
  int get exitCode => passed ? 0 : 1;
}
