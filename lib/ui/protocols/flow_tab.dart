import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../models/models.dart';
import '../../services/captures.dart' show captureText, parseCaptureText;
import '../../services/executor.dart';
import '../../services/flows/flow_model.dart';
import '../../services/protocols/message_log.dart' show formatClock;
import '../../state/app_state.dart';
import '../../theme.dart';
import '../help_tip.dart';
import 'protocol_widgets.dart';

/// The Flow tab of a WebSocket, SSE or gRPC request: the steps to run, the
/// Run flow button, and the outcome of the last run (per-step pass or
/// fail, script tests and the transcript). See
/// docs/design/streaming-flows.md.
class FlowTab extends StatefulWidget {
  const FlowTab({super.key, required this.tab});

  final RequestTab tab;

  @override
  State<FlowTab> createState() => _FlowTabState();
}

class _FlowTabState extends State<FlowTab> {
  late FlowConfig _flow = FlowConfig.of(_req);

  RequestModel get _req => widget.tab.request;
  RequestKind get _kind => _req.kind;

  @override
  void didUpdateWidget(FlowTab old) {
    super.didUpdateWidget(old);
    if (!identical(old.tab.request, _req)) _flow = FlowConfig.of(_req);
  }

  /// Saves the flow into the request and marks the tab as edited.
  void _save([VoidCallback? change]) {
    if (change != null) setState(change);
    _flow.saveTo(_req);
    context.read<AppState>().touchActive();
  }

  void _add(FlowStepKind kind) => _save(
    () => _flow.steps.add(
      FlowStep(
        kind: kind,
        match: FlowMatch.any,
        payload: _kind == RequestKind.grpc
            ? FlowPayload.json
            : FlowPayload.text,
        text: _kind == RequestKind.grpc ? '{}' : '',
      ),
    ),
  );

  void _move(int from, int to) => _save(() {
    final s = _flow.steps.removeAt(from);
    _flow.steps.insert(to, s);
  });

  Future<void> _run() async {
    FocusManager.instance.primaryFocus?.unfocus();
    await context.read<AppState>().runFlow(widget.tab);
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final tab = widget.tab;
    final run = tab.flowRun;
    final running = tab.flowRunning;
    // The last run's results line up with the steps only while the flow is
    // unchanged; after an edit they are still shown under the run summary.
    final results = run?.flow?.steps ?? const <FlowStepResult>[];
    final steps = _flow.steps;
    return ListView(
      padding: tabPadding,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            HelpHover(
              running
                  ? 'Stop the flow now. Steps not reached are reported as not '
                        'run.'
                  : 'Connect on a new connection, run every step in order and '
                        'show which passed. The pre-request and test scripts '
                        'run too. The connection on the Message tab is left '
                        'alone.',
              title: running ? 'Stop' : 'Run flow',
              child: FilledButton.icon(
                onPressed: running ? () => state.stopFlow(tab) : _run,
                icon: Icon(running ? Icons.stop : Icons.play_arrow, size: 18),
                label: Text(running ? 'Stop' : 'Run flow'),
              ),
            ),
            if (running)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else if (run != null)
              _RunVerdict(result: run),
          ],
        ),
        const SizedBox(height: 14),
        Wrap(
          spacing: 12,
          runSpacing: 10,
          children: [
            SizedBox(
              width: 170,
              child: HelpField(
                label: 'Time limit (ms)',
                help:
                    'The whole run, connecting and every step, must finish '
                    'within this. The step running when it is reached fails.',
                example: '60000',
                number: true,
                value: '${_flow.timeoutMs}',
                // Only the upper bound while typing: the lower one would turn the
                // first digit of 5000 into 100. Loading enforces it.
                onChanged: (v) => _save(
                  () => _flow.timeoutMs = (int.tryParse(v) ?? 0).clamp(
                    0,
                    maxTimeoutMs,
                  ),
                ),
              ),
            ),
            SizedBox(
              width: 170,
              child: HelpField(
                label: 'Listen (ms)',
                help: _kind == RequestKind.grpc
                    ? 'How long a server or bidirectional stream may go on '
                          'after the last step before it is cancelled. Unary '
                          'calls always wait for their answer.'
                    : 'Without steps: how long to stay connected and record '
                          'messages before closing. The run passes if the '
                          'connection opened.',
                example: '1000',
                number: true,
                value: '${_flow.listenMs}',
                onChanged: (v) => _save(
                  () => _flow.listenMs = (int.tryParse(v) ?? 0).clamp(
                    0,
                    maxTimeoutMs,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        SectionTitle(
          'Steps',
          help:
              'Run in order. Send sends a message; Expect waits for a '
              'received message that matches, starting after the one the '
              'previous Expect matched (earlier arrivals count too); Wait '
              'pauses; Close closes. {{variables}} are filled in as each step '
              'starts, so a value captured by one step can be sent by the '
              'next.',
          example: 'Send {"op":"subscribe"} → Expect JSON type = "ready"',
        ),
        if (steps.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              _kind == RequestKind.grpc
                  ? 'No steps yet. Run flow calls the method with the message '
                        'from the Message tab and passes when the call ends '
                        'with OK.'
                  : 'No steps yet. Run flow connects, records messages for '
                        '${_flow.listenMs} ms and passes when the connection '
                        'opens. Add steps to send and check messages.',
              style: TextStyle(color: Palette.textDim, fontSize: 12.5),
            ),
          ),
        for (var i = 0; i < steps.length; i++)
          _StepCard(
            key: ObjectKey(steps[i]),
            index: i,
            count: steps.length,
            step: steps[i],
            kind: _kind,
            // After an edit the last run's results may no longer line up.
            result:
                i < results.length &&
                    !results[i].implicit &&
                    results[i].label == flowStepLabel(steps[i])
                ? results[i]
                : null,
            onChanged: _save,
            onMove: (to) => _move(i, to),
            onDelete: () => _save(() => steps.removeAt(i)),
          ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final k in FlowStepKind.values)
              if (k.supports(_kind))
                HelpHover(
                  _addHelp(k),
                  title: 'Add ${k.label}',
                  child: OutlinedButton.icon(
                    onPressed: () => _add(k),
                    icon: const Icon(Icons.add, size: 16),
                    label: Text(k.label),
                  ),
                ),
          ],
        ),
        if (run != null) ...[
          const Divider(height: 32),
          _RunDetails(result: run),
        ],
      ],
    );
  }

  String _addHelp(FlowStepKind k) => switch (k) {
    FlowStepKind.send =>
      _kind == RequestKind.grpc
          ? 'Add a step that sends one request message (JSON). Unary and '
                'server-streaming calls take exactly one.'
          : 'Add a step that sends a message.',
    FlowStepKind.expect =>
      'Add a step that waits for a received message that matches a check, '
          'and can capture values from it into variables.',
    FlowStepKind.wait => 'Add a pause.',
    FlowStepKind.close => switch (_kind) {
      RequestKind.grpc =>
        'Add a step that ends the request stream (client and bidirectional '
            'streaming); the server can still answer.',
      RequestKind.sse => 'Add a step that stops the stream.',
      _ => 'Add a step that closes the connection politely.',
    },
    FlowStepKind.expectStatus =>
      'Add a step that ends the request stream, waits for the call to end '
          'and checks its status (OK by default).',
  };
}

/// One step: its kind, its fields, and the outcome of the last run.
class _StepCard extends StatelessWidget {
  const _StepCard({
    super.key,
    required this.index,
    required this.count,
    required this.step,
    required this.kind,
    required this.result,
    required this.onChanged,
    required this.onMove,
    required this.onDelete,
  });

  final int index;
  final int count;
  final FlowStep step;
  final RequestKind kind;
  final FlowStepResult? result;
  final void Function([VoidCallback? change]) onChanged;
  final ValueChanged<int> onMove;
  final VoidCallback onDelete;

  void _set(VoidCallback change) => onChanged(change);

  @override
  Widget build(BuildContext context) {
    final r = result;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 10),
      decoration: BoxDecoration(
        border: Border.all(
          color: r == null
              ? Palette.border
              : r.passed
              ? Palette.get_
              : r.state == FlowStepState.failed
              ? Palette.delete
              : Palette.border,
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '${index + 1}',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: Palette.textDim,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 220),
                    child: HelpDropdown<FlowStepKind>(
                      label: 'Step',
                      help:
                          'What this step does. Changing it keeps what you '
                          'typed for the other kinds until you save.',
                      value: step.kind,
                      items: {
                        for (final k in FlowStepKind.values)
                          if (k.supports(kind) || k == step.kind) k: k.label,
                      },
                      onChanged: (k) => _set(() => step.kind = k),
                    ),
                  ),
                ),
              ),
              _iconButton(
                Icons.arrow_upward,
                'Move up',
                'Run this step one place earlier.',
                index == 0 ? null : () => onMove(index - 1),
              ),
              _iconButton(
                Icons.arrow_downward,
                'Move down',
                'Run this step one place later.',
                index == count - 1 ? null : () => onMove(index + 1),
              ),
              _iconButton(
                Icons.delete_outline,
                'Remove step',
                'Remove this step from the flow.',
                onDelete,
              ),
            ],
          ),
          const SizedBox(height: 10),
          ..._fields(),
          if (r != null) ...[
            const SizedBox(height: 8),
            _StepOutcome(result: r),
          ],
        ],
      ),
    );
  }

  Widget _iconButton(
    IconData icon,
    String title,
    String help,
    VoidCallback? onPressed,
  ) => HelpHover(
    help,
    title: title,
    child: IconButton(
      iconSize: 18,
      visualDensity: VisualDensity.compact,
      tooltip: null,
      icon: Icon(icon),
      onPressed: onPressed,
    ),
  );

  List<Widget> _fields() {
    const gap = SizedBox(height: 10);
    switch (step.kind) {
      case FlowStepKind.send:
        final grpc = kind == RequestKind.grpc;
        return [
          if (!grpc) ...[
            HelpDropdown<FlowPayload>(
              label: 'Send as',
              help:
                  'Text goes out as typed. JSON is checked first. Binary reads '
                  'the box as base64 and sends the bytes.',
              value: step.payload,
              items: const {
                FlowPayload.text: 'Text',
                FlowPayload.json: 'JSON',
                FlowPayload.binary: 'Binary (base64)',
              },
              onChanged: (p) => _set(() => step.payload = p),
            ),
            gap,
          ],
          HelpField(
            label: grpc ? 'Request message (JSON)' : 'Message',
            help: grpc
                ? 'One request message as JSON, checked against the method\'s '
                      'input type. {{variables}} are filled in when the step '
                      'runs.'
                : 'What to send. {{variables}} are filled in when the step '
                      'runs, including values captured by earlier steps.',
            example: grpc ? '{"name": "{{user}}"}' : '{"op": "subscribe"}',
            value: step.text,
            minLines: 1,
            maxLines: 6,
            mono: true,
            onChanged: (v) => onChanged(() => step.text = v),
          ),
        ];
      case FlowStepKind.expect:
        final m = step.match;
        return [
          HelpDropdown<FlowMatch>(
            label: 'Check',
            help:
                'How a received message is judged. Equals compares JSON as '
                'JSON when both sides are JSON. JSON paths look like '
                'data.items[0].id.',
            example: 'JSON field equals: type = ready',
            value: m,
            items: {for (final x in FlowMatch.values) x: x.label},
            onChanged: (x) => _set(() => step.match = x),
          ),
          if (m.usesPath) ...[
            gap,
            HelpField(
              label: 'JSON path',
              help:
                  'Where to look in the message, as for HTTP assertions: '
                  'dots for fields, [n] for list items.',
              example: 'data.items[0].id',
              value: step.path,
              mono: true,
              onChanged: (v) => onChanged(() => step.path = v),
            ),
          ],
          if (m.usesValue) ...[
            gap,
            HelpField(
              label: switch (m) {
                FlowMatch.regex => 'Regular expression',
                FlowMatch.contains => 'Text',
                FlowMatch.jsonSchema => 'JSON schema',
                _ => 'Expected value',
              },
              help: switch (m) {
                FlowMatch.regex =>
                  'A regular expression the message must match somewhere; '
                      'use ^ and \$ to match the whole message.',
                FlowMatch.contains => 'Text the message must contain.',
                FlowMatch.jsonEquals =>
                  'The value at the path. Text is compared as it is; numbers, '
                      'true, false, null, lists and objects as JSON.',
                FlowMatch.jsonSchema =>
                  'A JSON Schema (2020-12) as JSON or YAML that the whole '
                      'message must match, as for the HTTP test "Matches '
                      'JSON schema".',
                _ => 'The whole message, exactly (or the same JSON).',
              },
              example: switch (m) {
                FlowMatch.regex => r'^tick \d+$',
                FlowMatch.jsonEquals => 'ready',
                FlowMatch.jsonSchema =>
                  '{"type": "object", "required": ["id"]}',
                _ => 'pong',
              },
              value: step.value,
              mono: true,
              onChanged: (v) => onChanged(() => step.value = v),
            ),
          ],
          if (kind == RequestKind.sse) ...[
            gap,
            HelpField(
              label: 'Event name',
              help:
                  'Only events with this name can match. Empty: any event. '
                  'Events without a name are called "message".',
              example: 'price',
              value: step.event,
              onChanged: (v) => onChanged(() => step.event = v),
            ),
          ],
          gap,
          HelpField(
            label: 'Timeout (ms)',
            help:
                'How long to wait for a matching message. If the connection '
                'closes first, the step fails at once.',
            example: '10000',
            number: true,
            value: '${step.timeoutMs}',
            onChanged: (v) => onChanged(
              () => step.timeoutMs = (int.tryParse(v) ?? 0).clamp(
                0,
                maxTimeoutMs,
              ),
            ),
          ),
          gap,
          HelpField(
            label: 'Captures',
            help:
                'Save values from the matched message into variables, one '
                'per line: name = source. The message is the body, so '
                'body.token or a bare path such as data.id work.',
            example: 'token = body.token',
            value: captureText(step.captures),
            minLines: 1,
            maxLines: 4,
            mono: true,
            onChanged: (v) =>
                onChanged(() => step.captures = parseCaptureText(v)),
          ),
        ];
      case FlowStepKind.wait:
        return [
          HelpField(
            label: 'Wait (ms)',
            help: 'How long to pause before the next step.',
            example: '500',
            number: true,
            value: '${step.ms}',
            onChanged: (v) => onChanged(
              () => step.ms = (int.tryParse(v) ?? 0).clamp(0, maxTimeoutMs),
            ),
          ),
        ];
      case FlowStepKind.close:
        return [
          Text(switch (kind) {
            RequestKind.grpc =>
              'Ends the request stream. The server can still answer; the '
                  'call ends when it sends its status.',
            RequestKind.sse => 'Stops the stream.',
            _ =>
              'Closes the connection politely (code 1000). Later Expect '
                  'steps can still match messages that already arrived.',
          }, style: TextStyle(fontSize: 12.5, color: Palette.textDim)),
        ];
      case FlowStepKind.expectStatus:
        return [
          HelpField(
            label: 'Status',
            help:
                'The status the call must end with: a name such as OK or '
                'NOT_FOUND, or its number. The request stream is ended first '
                'if it is still open.',
            example: 'NOT_FOUND',
            value: step.status,
            onChanged: (v) => onChanged(() => step.status = v),
          ),
          gap,
          HelpField(
            label: 'Timeout (ms)',
            help: 'How long to wait for the call to end.',
            example: '10000',
            number: true,
            value: '${step.timeoutMs}',
            onChanged: (v) => onChanged(
              () => step.timeoutMs = (int.tryParse(v) ?? 0).clamp(
                0,
                maxTimeoutMs,
              ),
            ),
          ),
        ];
    }
  }
}

/// ✓ / ✗ / – and the message of one step's last run.
class _StepOutcome extends StatelessWidget {
  const _StepOutcome({required this.result});

  final FlowStepResult result;

  @override
  Widget build(BuildContext context) {
    final (icon, color, word) = switch (result.state) {
      FlowStepState.passed => (Icons.check_circle, Palette.get_, 'Passed'),
      FlowStepState.failed => (Icons.cancel, Palette.delete, 'Failed'),
      FlowStepState.notRun => (
        Icons.remove_circle_outline,
        Palette.textDim,
        'Not run',
      ),
    };
    final text = result.state == FlowStepState.notRun
        ? 'Not run: an earlier step failed.'
        : result.message;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        HelpHover(
          'The outcome of this step in the last run.',
          title: word,
          child: Icon(icon, size: 16, color: color),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: SelectableText(
            text,
            style: TextStyle(fontSize: 12, color: color),
          ),
        ),
      ],
    );
  }
}

/// "Passed in 820 ms" or "Failed: 2/4 steps passed".
class _RunVerdict extends StatelessWidget {
  const _RunVerdict({required this.result});

  final ExecResult result;

  @override
  Widget build(BuildContext context) {
    final f = result.flow;
    final pass = result.pass;
    final ms = result.response.durationMs;
    final text = pass
        ? 'Passed in $ms ms'
        : f == null || !f.opened
        ? 'Failed: not connected'
        : 'Failed: ${f.summary}';
    return HelpHover(
      'A flow passes when it connects, every step passes in order and every '
      'script test passes.',
      title: pass ? 'Passed' : 'Failed',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            pass ? Icons.check_circle : Icons.cancel,
            size: 18,
            color: pass ? Palette.get_ : Palette.delete,
          ),
          const SizedBox(width: 6),
          Text(
            text,
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: pass ? Palette.get_ : Palette.delete,
            ),
          ),
        ],
      ),
    );
  }
}

/// Everything about the last run below the steps: errors, the implicit
/// status check, script tests and the transcript.
class _RunDetails extends StatelessWidget {
  const _RunDetails({required this.result});

  final ExecResult result;

  /// Transcript lines shown; the copy button copies them all.
  static const _shown = 500;

  String _transcriptText() => [
    for (final m in result.flow?.transcript ?? const <FlowMessage>[])
      '${formatClock(m.time)} ${switch (m.direction) {
        FlowDirection.sent => 'SENT',
        FlowDirection.received => 'RECEIVED',
        FlowDirection.system => 'SYSTEM',
      }}${m.event == null ? '' : ' [${m.event}]'} ${m.data}',
  ].join('\n');

  @override
  Widget build(BuildContext context) {
    final f = result.flow;
    final error = result.response.error;
    final transcript = f?.transcript ?? const <FlowMessage>[];
    final shown = transcript.length > _shown
        ? transcript.sublist(transcript.length - _shown)
        : transcript;
    final implicit = f?.steps.where((s) => s.implicit) ?? const [];
    final line = TextStyle(fontSize: 12, fontFamily: 'monospace');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SelectableText(
              error,
              style: TextStyle(color: Palette.delete, fontSize: 12.5),
            ),
          ),
        for (final s in implicit)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.label,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                _StepOutcome(result: s),
              ],
            ),
          ),
        if (result.scriptError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SelectableText(
              'Script error: ${result.scriptError}',
              style: TextStyle(color: Palette.delete, fontSize: 12.5),
            ),
          ),
        if (result.scriptTests.isNotEmpty) ...[
          const SectionTitle(
            'Script tests',
            help:
                'pm.test results from the test scripts, which see '
                'pm.messages.',
          ),
          for (final t in result.scriptTests)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: SelectableText(
                '${t.pass ? '✓' : '✗'} ${t.name}'
                '${t.error == null ? '' : ' — ${t.error}'}',
                style: TextStyle(
                  fontSize: 12.5,
                  color: t.pass ? Palette.get_ : Palette.delete,
                ),
              ),
            ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            Expanded(
              child: SectionTitle(
                'Transcript (${transcript.length + (f?.dropped ?? 0)})',
                help:
                    'What was sent (↑) and received (↓) in the last run, and '
                    'notes about the connection (·), oldest first.',
              ),
            ),
            if (transcript.isNotEmpty)
              HelpHover(
                'Copy the whole transcript as text.',
                title: 'Copy transcript',
                child: TextButton.icon(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: _transcriptText()));
                    ScaffoldMessenger.of(context)
                      ..hideCurrentSnackBar()
                      ..showSnackBar(
                        const SnackBar(content: Text('Transcript copied')),
                      );
                  },
                  icon: const Icon(Icons.copy, size: 16),
                  label: const Text('Copy'),
                ),
              ),
          ],
        ),
        if (transcript.length > shown.length)
          Text(
            'Showing the last ${shown.length} lines.',
            style: TextStyle(fontSize: 11.5, color: Palette.textDim),
          ),
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            border: Border.all(color: Palette.border),
            borderRadius: BorderRadius.circular(6),
          ),
          child: transcript.isEmpty
              ? Text(
                  'Nothing was sent or received.',
                  style: TextStyle(fontSize: 12, color: Palette.textDim),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final m in shown)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: SelectableText(
                          '${formatClock(m.time)} '
                          '${switch (m.direction) {
                            FlowDirection.sent => '↑',
                            FlowDirection.received => '↓',
                            FlowDirection.system => '·',
                          }} '
                          '${m.event == null || m.event == 'message' ? '' : '[${m.event}] '}'
                          '${m.data.length > 600 ? '${m.data.substring(0, 600)}…' : m.data}',
                          style: line.copyWith(
                            color: m.error
                                ? Palette.delete
                                : m.direction == FlowDirection.system
                                ? Palette.textDim
                                : null,
                          ),
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}
