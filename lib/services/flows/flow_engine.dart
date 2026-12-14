/// Runs a flow: opens the connection, runs every step in order within its
/// time limits and records what was sent and received. Pure Dart, so the
/// app runner and the CLI share it (see docs/design/streaming-flows.md).
library;

import 'dart:async';
import 'dart:math' as math;

import '../../models/models.dart';
import '../grpc/grpc_transport.dart' show GrpcStatus, grpcStatusNames;
import '../request_builder.dart' show substituteVars;
import '../var_scopes.dart';
import 'flow_match.dart';
import 'flow_model.dart';

export 'flow_match.dart' show FlowDirection, FlowMessage;

/// A failure a transport reports in words fit to show.
class FlowError implements Exception {
  const FlowError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Stops a running flow from outside (the runner's Stop, a CLI timeout).
class FlowCancel {
  final Completer<void> _done = Completer<void>();
  String _reason = 'Cancelled.';

  bool get isCancelled => _done.isCompleted;
  String get reason => _reason;

  /// Completes when [cancel] is called.
  Future<void> get whenCancelled => _done.future;

  void cancel([String reason = 'Cancelled.']) {
    if (_done.isCompleted) return;
    _reason = reason;
    _done.complete();
  }
}

/// Everything sent and received in one run, in order, with a way to wait
/// for the next entry. Keeps at most [capacity] entries (oldest dropped).
class FlowTranscript {
  FlowTranscript({this.capacity = 5000});

  final int capacity;
  final List<FlowMessage> _entries = [];
  int _next = 1;

  /// Entries dropped to stay within [capacity].
  int dropped = 0;
  Completer<void>? _waiter;

  /// Why no more messages will arrive (connection closed, call ended), or
  /// null while they still can.
  String? endedBecause;

  bool get ended => endedBecause != null;
  List<FlowMessage> get entries => List.unmodifiable(_entries);

  FlowMessage add(
    FlowDirection direction,
    String data, {
    String? event,
    bool binary = false,
    bool error = false,
    int? size,
  }) {
    final clipped = data.length > FlowMessage.maxDataChars
        ? data.substring(0, FlowMessage.maxDataChars)
        : data;
    final m = FlowMessage(
      seq: _next++,
      direction: direction,
      data: clipped,
      event: event,
      binary: binary,
      error: error,
      size: size ?? data.length,
    );
    _entries.add(m);
    if (_entries.length > capacity) {
      final extra = _entries.length - capacity;
      _entries.removeRange(0, extra);
      dropped += extra;
    }
    wake();
    return m;
  }

  /// Adds a system note.
  FlowMessage note(String text, {bool error = false}) =>
      add(FlowDirection.system, text, error: error);

  /// Marks the end of incoming messages; the first reason wins.
  void end(String reason) {
    endedBecause ??= reason;
    wake();
  }

  /// Wakes anyone waiting in [changed].
  void wake() {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  /// Completes on the next [add], [end] or [wake], or after [timeout].
  Future<void> changed(Duration timeout) {
    final w = _waiter ??= Completer<void>();
    return w.future.timeout(timeout, onTimeout: () {});
  }

  /// Received messages from [fromSeq] on. Entries are in [FlowMessage.seq]
  /// order without gaps, so this starts at the right place directly.
  Iterable<FlowMessage> receivedFrom(int fromSeq) {
    if (_entries.isEmpty) return const [];
    final start = (fromSeq - _entries.first.seq).clamp(0, _entries.length);
    return _entries
        .skip(start)
        .where((m) => m.direction == FlowDirection.received);
  }
}

/// The connection behind a flow. One instance per run.
abstract class FlowTransport {
  /// Opens the connection, recording into [transcript]. Throws [FlowError]
  /// when it cannot be opened.
  Future<void> open(FlowTranscript transcript);

  /// Sends [text] (variables already filled in) for [step]. Throws
  /// [FlowError] when it cannot be sent.
  Future<void> send(FlowStep step, String text);

  /// The `close` step.
  Future<void> close();

  /// Releases everything; safe to call more than once.
  Future<void> dispose();
}

/// A transport whose connection is one call that ends with a status
/// (gRPC).
abstract class FlowCallTransport extends FlowTransport {
  /// Whether the response side is a stream (server or bidirectional
  /// streaming), which may never end on its own.
  bool get streamsResponses;

  /// The status the call ended with, or null while it runs.
  GrpcStatus? get status;

  /// Sends the request's saved message (flows without a `send` step).
  Future<void> sendSaved();

  /// Ends the request stream.
  void halfClose();

  /// Waits up to [timeout] for the call to end; null when it has not.
  Future<GrpcStatus?> waitForEnd(Duration timeout);

  /// Cancels a call still running.
  Future<void> cancel();
}

enum FlowStepState { passed, failed, notRun }

/// The outcome of one step.
class FlowStepResult {
  const FlowStepResult({
    required this.index,
    required this.label,
    required this.state,
    this.message = '',
    this.durationMs = 0,
    this.implicit = false,
  });

  /// Position in the flow, from 0; implicit checks come after the last.
  final int index;
  final String label;
  final FlowStepState state;

  /// What happened: what matched, what was sent, or why it failed.
  final String message;
  final int durationMs;

  /// Added by the runner rather than written in the flow (the end-of-call
  /// status check of gRPC).
  final bool implicit;

  bool get passed => state == FlowStepState.passed;
}

/// The outcome of a flow run.
class FlowResult {
  FlowResult({
    required this.kind,
    required this.opened,
    required this.steps,
    required this.transcript,
    this.error,
    this.dropped = 0,
    this.durationMs = 0,
    this.status,
  });

  final RequestKind kind;

  /// The connection opened (for gRPC: the schema loaded and the call
  /// started).
  final bool opened;

  /// Why the run failed as a whole: no connection, cancelled. Step
  /// failures are in [steps].
  final String? error;
  final List<FlowStepResult> steps;

  /// Sent and received messages and connection notes, oldest first.
  final List<FlowMessage> transcript;

  /// Transcript entries dropped to keep memory bounded.
  final int dropped;
  final int durationMs;

  /// How a gRPC call ended, when it did.
  final GrpcStatus? status;

  bool get pass => opened && error == null && steps.every((s) => s.passed);

  int get passedSteps => steps.where((s) => s.passed).length;
  int get failedSteps =>
      steps.where((s) => s.state == FlowStepState.failed).length;

  /// The messages scripts see as `pm.messages`.
  List<FlowMessage> get messages => [
    for (final m in transcript)
      if (m.isMessage) m,
  ];

  /// "3/3 steps passed", "2/4 steps passed", "connected, 5 messages".
  String get summary {
    if (!opened) return 'not connected';
    final received = transcript
        .where((m) => m.direction == FlowDirection.received)
        .length;
    if (steps.isEmpty) {
      return 'connected, $received message${received == 1 ? '' : 's'} '
          'received';
    }
    return '$passedSteps/${steps.length} steps passed';
  }

  /// A copy without the transcript, for lists that keep many results.
  FlowResult withoutTranscript() => FlowResult(
    kind: kind,
    opened: opened,
    steps: steps,
    transcript: const [],
    error: error,
    dropped: dropped + transcript.length,
    durationMs: durationMs,
    status: status,
  );
}

/// Runs [request]'s flow over [transport]. [scopes] fill in variables (as
/// each step starts) and receive captures. [cancel] stops it from outside
/// (the runner's Stop, the CLI's `--timeout-request`).
Future<FlowResult> runFlow({
  required RequestModel request,
  required VarScopes scopes,
  required FlowTransport transport,
  FlowCancel? cancel,
}) async {
  final cfg = FlowConfig.of(request);
  final steps = cfg.steps;
  final clock = Stopwatch()..start();
  final budget = Duration(milliseconds: cfg.timeoutMs);
  final transcript = FlowTranscript();
  final stop = cancel ?? FlowCancel();
  unawaited(stop.whenCancelled.then((_) => transcript.wake()));

  Duration left() => budget - clock.elapsed;
  final results = <FlowStepResult>[];
  String? error;
  var opened = false;
  GrpcStatus? status;

  FlowResult finish() {
    // Steps never reached are listed, so every report shows the whole flow.
    for (
      var i = results.where((r) => !r.implicit).length;
      i < steps.length;
      i++
    ) {
      results.add(
        FlowStepResult(
          index: i,
          label: flowStepLabel(steps[i]),
          state: FlowStepState.notRun,
        ),
      );
    }
    return FlowResult(
      kind: request.kind,
      opened: opened,
      steps: results,
      transcript: transcript.entries,
      error: error,
      dropped: transcript.dropped,
      durationMs: clock.elapsedMilliseconds,
      status: status,
    );
  }

  String outOfTime() =>
      'The flow ran out of time (its limit is ${_seconds(budget)}).';

  try {
    // ------------------------------------------------------------ open
    try {
      await _bounded(transport.open(transcript), left(), stop);
      opened = true;
    } on _OutOfTime {
      error =
          'Could not connect within the flow\'s ${_seconds(budget)} '
          'limit.';
      return finish();
    } on _Cancelled {
      error = stop.reason;
      return finish();
    } on FlowError catch (e) {
      error = e.message;
      return finish();
    } catch (e) {
      // Anything else (a bad saved setting, a library error) is reported,
      // never thrown out of the run.
      error = 'Could not connect: $e';
      return finish();
    }

    final call = transport is FlowCallTransport ? transport : null;
    if (call != null && !steps.any((s) => s.kind == FlowStepKind.send)) {
      try {
        await call.sendSaved();
      } on FlowError catch (e) {
        error = e.message;
        return finish();
      } catch (e) {
        error = 'Could not send the saved message: $e';
        return finish();
      }
    }

    // ----------------------------------------------------------- steps
    var cursor = 1; // seq of the first message the next expect may match
    var failed = false;
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      final label = flowStepLabel(step);
      if (stop.isCancelled) {
        error = stop.reason;
        break;
      }
      final began = clock.elapsedMilliseconds;
      FlowStepResult done(FlowStepState state, String message) =>
          FlowStepResult(
            index: i,
            label: label,
            state: state,
            message: message,
            durationMs: clock.elapsedMilliseconds - began,
          );
      if (left() <= Duration.zero) {
        results.add(done(FlowStepState.failed, outOfTime()));
        failed = true;
        break;
      }
      if (!step.kind.supports(request.kind)) {
        results.add(
          done(
            FlowStepState.failed,
            '${request.kind.label} requests cannot use a '
            '"${step.kind.label}" step.',
          ),
        );
        failed = true;
        break;
      }

      FlowStepResult result;
      switch (step.kind) {
        case FlowStepKind.send:
          final text = substituteVars(step.text, scopes.resolve());
          try {
            await _bounded(transport.send(step, text), left(), stop);
            result = done(
              FlowStepState.passed,
              'Sent ${_count(text.length, 'character')}.',
            );
          } on FlowError catch (e) {
            result = done(FlowStepState.failed, e.message);
          } on _OutOfTime {
            result = done(FlowStepState.failed, outOfTime());
          } on _Cancelled {
            error = stop.reason;
            result = done(FlowStepState.failed, stop.reason);
          } catch (e) {
            result = done(FlowStepState.failed, 'Not sent: $e');
          }
        case FlowStepKind.expect:
          final e = PreparedExpect(step, scopes.resolve());
          final stepLimit = Duration(milliseconds: step.timeoutMs);
          final r = await _expect(e, transcript, cursor, stepLimit, left, stop);
          if (r.hit != null) {
            cursor = r.hit!.seq + 1;
            final captured = captureFromMessage(step.captures, r.hit!);
            if (captured.isNotEmpty) scopes.capture(captured);
            final missing = step.captures.keys
                .where((k) => k.trim().isNotEmpty && !captured.containsKey(k))
                .toList();
            result = done(
              FlowStepState.passed,
              'Matched message #${r.hit!.seq}: '
              '"${previewText(r.hit!.data)}"'
              '${captured.isEmpty ? '' : '; captured ${captured.keys.join(', ')}'}'
              '${missing.isEmpty ? '' : '; not found for ${missing.join(', ')}'}',
            );
          } else {
            if (stop.isCancelled) error = stop.reason;
            result = done(
              FlowStepState.failed,
              r.timedOutFlow ? outOfTime() : r.why,
            );
          }
        case FlowStepKind.wait:
          final want = Duration(milliseconds: step.ms);
          final wait = want < left() ? want : left();
          try {
            await _sleep(wait, stop);
            result = wait < want
                ? done(FlowStepState.failed, outOfTime())
                : done(FlowStepState.passed, 'Waited ${step.ms} ms.');
          } on _Cancelled {
            error = stop.reason;
            result = done(FlowStepState.failed, stop.reason);
          }
        case FlowStepKind.close:
          try {
            await _bounded(transport.close(), left(), stop);
            result = done(
              FlowStepState.passed,
              call == null
                  ? 'Closed the connection.'
                  : 'Ended the request '
                        'stream.',
            );
          } on _OutOfTime {
            result = done(FlowStepState.failed, outOfTime());
          } on _Cancelled {
            error = stop.reason;
            result = done(FlowStepState.failed, stop.reason);
          } catch (e) {
            result = done(FlowStepState.failed, 'Could not close: $e');
          }
        case FlowStepKind.expectStatus:
          final c = call!;
          c.halfClose();
          final stepLimit = Duration(milliseconds: step.timeoutMs);
          final wait = stepLimit < left() ? stepLimit : left();
          GrpcStatus? got;
          try {
            got = await _bounded(c.waitForEnd(wait), null, stop);
          } on _Cancelled {
            error = stop.reason;
          }
          status = got ?? status;
          final want = substituteVars(step.status, scopes.resolve()).trim();
          if (got == null) {
            result = done(
              FlowStepState.failed,
              error ??
                  (wait < stepLimit
                      ? outOfTime()
                      : 'The call did not end within '
                            '${_seconds(stepLimit)}.'),
            );
          } else {
            final code = grpcStatusCode(want);
            if (code == null) {
              result = done(
                FlowStepState.failed,
                '"$want" is not a gRPC status: use a name such as OK or '
                'NOT_FOUND, or a number from 0 to 16.',
              );
            } else {
              result = done(
                got.code == code ? FlowStepState.passed : FlowStepState.failed,
                got.code == code
                    ? 'The call ended with $got.'
                    : 'Expected ${GrpcStatus(code).name}, the call ended '
                          'with $got.',
              );
            }
          }
      }
      results.add(result);
      if (!result.passed) {
        failed = true;
        break;
      }
    }

    // --------------------------------------------------- after the steps
    if (!failed && error == null) {
      if (call != null) {
        status =
            await _endCall(call, steps, cfg, left, stop, results) ?? status;
      } else if (steps.isEmpty && cfg.listenMs > 0) {
        // Requests without steps: stay a moment and record what comes.
        final window = Duration(milliseconds: cfg.listenMs);
        final wait = window < left() ? window : left();
        final until = clock.elapsed + wait;
        while (!transcript.ended && !stop.isCancelled) {
          final rest = until - clock.elapsed;
          if (rest <= Duration.zero) break;
          await transcript.changed(rest);
        }
      }
    }
    if (call != null) status = call.status ?? status;
    return finish();
  } finally {
    await transport.dispose();
  }
}

/// The end of a gRPC call: half-closes, then (without an explicit
/// `expectStatus`) waits for the status and adds the implicit check.
Future<GrpcStatus?> _endCall(
  FlowCallTransport call,
  List<FlowStep> steps,
  FlowConfig cfg,
  Duration Function() left,
  FlowCancel stop,
  List<FlowStepResult> results,
) async {
  call.halfClose();
  final explicit = steps.any((s) => s.kind == FlowStepKind.expectStatus);
  if (explicit) return call.status;
  final window = call.streamsResponses
      ? Duration(milliseconds: math.max(cfg.listenMs, 0))
      : left();
  final wait = window < left() ? window : left();
  final began = DateTime.now();
  GrpcStatus? got;
  try {
    got = await _bounded(call.waitForEnd(wait), null, stop);
  } on _Cancelled {
    // Reported by the caller through the step list being complete.
  }
  final ms = DateTime.now().difference(began).inMilliseconds;
  const label = 'Status is OK (end of call)';
  if (got != null) {
    results.add(
      FlowStepResult(
        index: steps.length,
        label: label,
        state: got.ok ? FlowStepState.passed : FlowStepState.failed,
        message: 'The call ended with $got.',
        durationMs: ms,
        implicit: true,
      ),
    );
    return got;
  }
  if (call.streamsResponses && !stop.isCancelled) {
    results.add(
      FlowStepResult(
        index: steps.length,
        label: label,
        state: FlowStepState.passed,
        message:
            'The server was still streaming after the last step; the call '
            'was cancelled.',
        durationMs: ms,
        implicit: true,
      ),
    );
  } else {
    results.add(
      FlowStepResult(
        index: steps.length,
        label: label,
        state: FlowStepState.failed,
        message: stop.isCancelled
            ? stop.reason
            : 'The call did not end within the flow\'s time limit.',
        durationMs: ms,
        implicit: true,
      ),
    );
  }
  await call.cancel();
  return null;
}

class _ExpectOutcome {
  _ExpectOutcome.hit(FlowMessage this.hit) : why = '', timedOutFlow = false;
  _ExpectOutcome.miss(this.why, {this.timedOutFlow = false}) : hit = null;
  final FlowMessage? hit;
  final String why;
  final bool timedOutFlow;
}

Future<_ExpectOutcome> _expect(
  PreparedExpect e,
  FlowTranscript t,
  int cursor,
  Duration stepLimit,
  Duration Function() flowLeft,
  FlowCancel stop,
) async {
  // A step that can never match (a bad regular expression) fails at once.
  if (e.invalid != null) return _ExpectOutcome.miss(e.invalid!);
  final clock = Stopwatch()..start();
  // Each message is checked once, however often the step wakes up.
  var next = cursor;
  var seen = 0;
  FlowMessage? last;
  while (true) {
    for (final m in t.receivedFrom(next)) {
      next = m.seq + 1;
      final o = e.check(m);
      if (o.problem != null) return _ExpectOutcome.miss(o.problem!);
      if (o.matched) return _ExpectOutcome.hit(m);
      seen++;
      last = m;
    }
    String unmatched() => seen == 0
        ? 'nothing was received after the previous match'
        : '${_count(seen, 'message')} received after the previous match did '
              'not match; the last was "${previewText(last!.data)}"';
    if (stop.isCancelled) return _ExpectOutcome.miss(stop.reason);
    if (t.ended) {
      return _ExpectOutcome.miss(
        '${t.endedBecause} before a matching message arrived '
        '(${unmatched()}).',
      );
    }
    final stepRest = stepLimit - clock.elapsed;
    final flowRest = flowLeft();
    if (flowRest <= Duration.zero && flowRest < stepRest) {
      return _ExpectOutcome.miss('', timedOutFlow: true);
    }
    if (stepRest <= Duration.zero) {
      return _ExpectOutcome.miss(
        'No matching message within ${_seconds(stepLimit)}: ${unmatched()}.',
      );
    }
    await t.changed(stepRest < flowRest ? stepRest : flowRest);
  }
}

/// Waits [d], or less when [stop] is cancelled; the timer goes with it.
Future<void> _sleep(Duration d, FlowCancel stop) {
  if (stop.isCancelled) return Future.error(_Cancelled());
  final done = Completer<void>();
  final timer = Timer(d, () {
    if (!done.isCompleted) done.complete();
  });
  stop.whenCancelled.then((_) {
    timer.cancel();
    if (!done.isCompleted) done.completeError(_Cancelled());
  });
  return done.future;
}

class _OutOfTime implements Exception {}

class _Cancelled implements Exception {}

/// [work], given up after [timeout] (null: no limit) or when [stop] is
/// cancelled.
Future<T> _bounded<T>(Future<T> work, Duration? timeout, FlowCancel stop) {
  if (stop.isCancelled) {
    work.ignore();
    return Future.error(_Cancelled());
  }
  final out = Completer<T>();
  Timer? timer;
  if (timeout != null) {
    timer = Timer(timeout <= Duration.zero ? Duration.zero : timeout, () {
      if (!out.isCompleted) out.completeError(_OutOfTime());
    });
  }
  work.then(
    (v) {
      if (!out.isCompleted) out.complete(v);
    },
    onError: (Object e, StackTrace s) {
      if (!out.isCompleted) out.completeError(e, s);
    },
  );
  stop.whenCancelled.then((_) {
    if (!out.isCompleted) out.completeError(_Cancelled());
  });
  return out.future.whenComplete(() => timer?.cancel());
}

/// The code of a gRPC status written as a name (`NOT_FOUND`, any case) or
/// a number; null when it is neither.
int? grpcStatusCode(String text) {
  final t = text.trim();
  final n = int.tryParse(t);
  if (n != null) return n >= 0 && n <= 16 ? n : null;
  final i = grpcStatusNames.indexOf(t.toUpperCase().replaceAll(' ', '_'));
  return i < 0 ? null : i;
}

String _seconds(Duration d) {
  final ms = d.inMilliseconds;
  if (ms % 1000 == 0) return '${ms ~/ 1000} s';
  return ms < 1000 ? '$ms ms' : '${(ms / 1000).toStringAsFixed(1)} s';
}

String _count(int n, String noun) => '$n $noun${n == 1 ? '' : 's'}';
