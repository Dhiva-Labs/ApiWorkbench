/// The steps of a WebSocket, Server-Sent Events or gRPC flow, kept in
/// `RequestModel.protocolConfig['flow']` (see docs/design/streaming-flows.md).
library;

import '../../models/models.dart';

/// The key of [RequestModel.protocolConfig] that holds the flow.
const flowConfigKey = 'flow';

/// What a step does.
enum FlowStepKind { send, expect, wait, close, expectStatus }

extension FlowStepKindInfo on FlowStepKind {
  String get label => switch (this) {
    FlowStepKind.send => 'Send',
    FlowStepKind.expect => 'Expect',
    FlowStepKind.wait => 'Wait',
    FlowStepKind.close => 'Close',
    FlowStepKind.expectStatus => 'Expect status',
  };

  /// Whether a request of [kind] can use this step.
  bool supports(RequestKind kind) => switch (this) {
    FlowStepKind.send => kind != RequestKind.sse,
    FlowStepKind.expectStatus => kind == RequestKind.grpc,
    _ => true,
  };
}

/// How an `expect` step decides that a received message is the one.
///
/// A new check type is a value here plus a case in `matchMessage`
/// (flow_match.dart); the Flow tab lists every value.
enum FlowMatch {
  any,
  contains,
  equals,
  regex,
  jsonEquals,
  jsonExists,
  jsonSchema,
}

extension FlowMatchInfo on FlowMatch {
  String get label => switch (this) {
    FlowMatch.any => 'Any message',
    FlowMatch.contains => 'Contains',
    FlowMatch.equals => 'Equals',
    FlowMatch.regex => 'Matches regex',
    FlowMatch.jsonEquals => 'JSON field equals',
    FlowMatch.jsonExists => 'JSON field exists',
    FlowMatch.jsonSchema => 'Matches JSON schema',
  };

  /// Uses [FlowStep.path] (a JSON path).
  bool get usesPath =>
      this == FlowMatch.jsonEquals || this == FlowMatch.jsonExists;

  /// Uses [FlowStep.value].
  bool get usesValue => this != FlowMatch.any && this != FlowMatch.jsonExists;
}

/// How a `send` step's text goes out (WebSocket): as typed, checked as
/// JSON first, or decoded from base64 into a binary frame.
enum FlowPayload { text, json, binary }

/// One step of a flow. Fields its kind does not use are ignored (and not
/// saved), so switching a step's kind in the editor loses nothing until
/// the request is saved.
class FlowStep {
  FlowStep({
    this.kind = FlowStepKind.expect,
    this.text = '',
    this.payload = FlowPayload.text,
    this.match = FlowMatch.any,
    this.value = '',
    this.path = '',
    this.event = '',
    this.timeoutMs = defaultStepTimeoutMs,
    this.ms = 1000,
    this.status = 'OK',
    Map<String, String>? captures,
  }) : captures = captures ?? {};

  static const defaultStepTimeoutMs = 10000;

  FlowStepKind kind;

  /// `send`: the message, `{{variables}}` allowed.
  String text;
  FlowPayload payload;

  /// `expect`: the check, its expected value and JSON path, and for SSE an
  /// event name the message must have ('' = any event).
  FlowMatch match;
  String value;
  String path;
  String event;

  /// `expect` and `expectStatus`: how long to wait.
  int timeoutMs;

  /// `wait`: the pause.
  int ms;

  /// `expectStatus`: a gRPC status name (`OK`, `NOT_FOUND`) or number.
  String status;

  /// `expect`: variable name → source in the matched message
  /// (`body.token`, or a bare JSON path).
  Map<String, String> captures;

  FlowStep clone() => FlowStep(
    kind: kind,
    text: text,
    payload: payload,
    match: match,
    value: value,
    path: path,
    event: event,
    timeoutMs: timeoutMs,
    ms: ms,
    status: status,
    captures: Map.of(captures),
  );

  Map<String, dynamic> toJson() => {
    'type': kind.name,
    ...switch (kind) {
      FlowStepKind.send => {
        'text': text,
        if (payload != FlowPayload.text) 'as': payload.name,
      },
      FlowStepKind.expect => {
        'match': match.name,
        if (value.isNotEmpty) 'value': value,
        if (path.isNotEmpty) 'path': path,
        if (event.isNotEmpty) 'event': event,
        if (timeoutMs != defaultStepTimeoutMs) 'timeoutMs': timeoutMs,
        if (captures.isNotEmpty) 'captures': Map.of(captures),
      },
      FlowStepKind.wait => {'ms': ms},
      FlowStepKind.close => const <String, dynamic>{},
      FlowStepKind.expectStatus => {
        'status': status,
        if (timeoutMs != defaultStepTimeoutMs) 'timeoutMs': timeoutMs,
      },
    },
  };

  factory FlowStep.fromJson(Map<String, dynamic> j) {
    String str(String key) => j[key] is String ? j[key] as String : '';
    int intOf(String key, int fallback, int max) {
      final v = j[key];
      final n = v is num ? v.toInt() : (v is String ? int.tryParse(v) : null);
      return (n ?? fallback).clamp(0, max);
    }

    final status = str('status').trim();
    return FlowStep(
      kind: FlowStepKind.values.asNameMap()[j['type']] ?? FlowStepKind.expect,
      text: str('text'),
      payload: FlowPayload.values.asNameMap()[j['as']] ?? FlowPayload.text,
      match: FlowMatch.values.asNameMap()[j['match']] ?? FlowMatch.any,
      value: str('value'),
      path: str('path'),
      event: str('event'),
      timeoutMs: intOf('timeoutMs', defaultStepTimeoutMs, maxTimeoutMs),
      ms: intOf('ms', 1000, maxTimeoutMs),
      status: status.isEmpty ? 'OK' : status,
      captures: {
        if (j['captures'] is Map)
          for (final e in (j['captures'] as Map).entries)
            if ('${e.key}'.trim().isNotEmpty) '${e.key}': '${e.value}',
      },
    );
  }
}

/// Longest any time limit may be: one hour.
const maxTimeoutMs = 3600000;

/// A request's flow: its steps and time limits.
class FlowConfig {
  FlowConfig({
    List<FlowStep>? steps,
    this.timeoutMs = defaultTimeoutMs,
    this.listenMs = defaultListenMs,
  }) : steps = steps ?? [];

  static const defaultTimeoutMs = 60000;
  static const defaultListenMs = 1000;

  List<FlowStep> steps;

  /// The whole run (connecting and every step) must finish within this.
  int timeoutMs;

  /// Without steps: how long to stay connected and record messages. Also
  /// how long a gRPC stream may run on after the last step.
  int listenMs;

  bool get isEmpty =>
      steps.isEmpty &&
      timeoutMs == defaultTimeoutMs &&
      listenMs == defaultListenMs;

  Map<String, dynamic> toJson() => {
    if (timeoutMs != defaultTimeoutMs) 'timeoutMs': timeoutMs,
    if (listenMs != defaultListenMs) 'listenMs': listenMs,
    'steps': [for (final s in steps) s.toJson()],
  };

  factory FlowConfig.fromJson(Object? json) {
    if (json is! Map) return FlowConfig();
    final j = json.cast<String, dynamic>();
    int intOf(String key, int fallback, int min) {
      final v = j[key];
      final n = v is num ? v.toInt() : null;
      return (n ?? fallback).clamp(min, maxTimeoutMs);
    }

    return FlowConfig(
      steps: [
        if (j['steps'] is List)
          for (final s in j['steps'] as List)
            if (s is Map) FlowStep.fromJson(s.cast<String, dynamic>()),
      ],
      timeoutMs: intOf('timeoutMs', defaultTimeoutMs, 100),
      listenMs: intOf('listenMs', defaultListenMs, 0),
    );
  }

  /// The flow saved in [request] (an empty one when it has none).
  static FlowConfig of(RequestModel request) =>
      FlowConfig.fromJson(request.protocolConfig[flowConfigKey]);

  /// Writes this flow into [request], leaving its other settings alone.
  void saveTo(RequestModel request) {
    if (isEmpty) {
      request.protocolConfig.remove(flowConfigKey);
    } else {
      request.protocolConfig[flowConfigKey] = toJson();
    }
  }

  FlowConfig clone() => FlowConfig.fromJson(toJson());
}

/// Whether requests of [kind] run as flows. Socket.IO and MQTT do not yet:
/// the runner reports them as skipped with [flowSkipReason].
bool runsAsFlow(RequestKind kind) =>
    kind == RequestKind.websocket ||
    kind == RequestKind.sse ||
    kind == RequestKind.grpc;

/// Why a request of [kind] is not run, or null when it is.
String? flowSkipReason(RequestKind kind) => switch (kind) {
  RequestKind.socketio || RequestKind.mqtt =>
    '${kind.label} requests are not run as flows yet. Open the request to '
        'use it by hand.',
  _ => null,
};

String _clip(String s, [int max = 60]) {
  final flat = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return flat.length <= max ? flat : '${flat.substring(0, max - 1)}…';
}

/// A one-line name for [s], as runners and reports show it: `Send
/// "hello"`, `Expect JSON type = "welcome"`, `Wait 200 ms`. Built from the
/// step as written (variables not filled in), so it never holds their
/// values.
String flowStepLabel(FlowStep s) {
  switch (s.kind) {
    case FlowStepKind.send:
      final what = s.payload == FlowPayload.binary ? 'binary ' : '';
      return 'Send $what"${_clip(s.text)}"';
    case FlowStepKind.expect:
      final on = s.event.trim().isEmpty ? '' : ' event "${s.event.trim()}"';
      final what = switch (s.match) {
        FlowMatch.any => 'any message',
        FlowMatch.contains => 'message containing "${_clip(s.value)}"',
        FlowMatch.equals => 'message equal to "${_clip(s.value)}"',
        FlowMatch.regex => 'message matching /${_clip(s.value)}/',
        FlowMatch.jsonEquals => 'JSON ${s.path.trim()} = "${_clip(s.value)}"',
        FlowMatch.jsonExists => 'JSON ${s.path.trim()} to exist',
        FlowMatch.jsonSchema => 'message matching a JSON schema',
      };
      return 'Expect$on $what';
    case FlowStepKind.wait:
      return 'Wait ${s.ms} ms';
    case FlowStepKind.close:
      return 'Close';
    case FlowStepKind.expectStatus:
      return 'Expect status ${s.status.trim().isEmpty ? 'OK' : s.status.trim()}';
  }
}
