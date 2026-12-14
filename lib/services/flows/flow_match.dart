/// Messages of a flow run and how `expect` steps match them.
library;

import 'dart:convert';

import '../../models/models.dart';
import '../assertions.dart' show jsonAtPath, jsonPathFound;
import '../captures.dart';
import '../contract_check.dart' show InlineSchema;
import '../request_builder.dart' show substituteVars;
import 'flow_model.dart';

/// Which way a transcript entry went.
enum FlowDirection { sent, received, system }

/// One entry of a flow's transcript: a message sent or received, or a
/// note about the connection (connected, closed, status).
class FlowMessage {
  FlowMessage({
    required this.seq,
    required this.direction,
    required this.data,
    this.event,
    this.binary = false,
    this.error = false,
    DateTime? time,
    int? size,
  }) : time = time ?? DateTime.now(),
       size = size ?? data.length;

  /// Position in the run, from 1; never reused, even when old entries are
  /// dropped.
  final int seq;
  final FlowDirection direction;

  /// The text, JSON of a gRPC message, or base64 of a binary frame. Very
  /// large messages are cut to [maxDataChars].
  final String data;

  /// The SSE event name (`message` when the stream named none).
  final String? event;
  final bool binary;

  /// A system note about a failure.
  final bool error;
  final DateTime time;

  /// Size of the message as it travelled, in bytes.
  final int size;

  /// Longest message text kept.
  static const maxDataChars = 1 << 20;

  bool get isMessage => direction != FlowDirection.system;

  /// The entry as `pm.messages` shows it to scripts.
  Map<String, Object?> toScript() => {
    'direction': direction.name,
    'data': data,
    'event': ?event,
    'binary': binary,
    'time': time.millisecondsSinceEpoch,
  };

  Map<String, Object?> toJson() => {
    'seq': seq,
    'direction': direction.name,
    'data': data,
    'event': ?event,
    if (binary) 'binary': true,
    if (error) 'error': true,
    'time': time.toUtc().toIso8601String(),
    'size': size,
  };
}

/// The outcome of checking one message against an `expect` step.
class MatchOutcome {
  const MatchOutcome.hit() : matched = true, problem = null;
  const MatchOutcome.miss() : matched = false, problem = null;

  /// The step itself is wrong (an invalid regular expression): it fails at
  /// once rather than waiting out its timeout.
  const MatchOutcome.invalid(String this.problem) : matched = false;

  final bool matched;
  final String? problem;
}

/// An `expect` step with its variables filled in, ready to check messages.
class PreparedExpect {
  PreparedExpect(FlowStep step, Map<String, String> vars)
    : match = step.match,
      value = substituteVars(step.value, vars),
      path = substituteVars(step.path, vars).trim(),
      event = substituteVars(step.event, vars).trim() {
    if (match == FlowMatch.regex) {
      try {
        _regex = RegExp(value);
      } on FormatException catch (e) {
        invalid = 'The regular expression "$value" is not valid: ${e.message}';
      }
    }
    if (match == FlowMatch.jsonSchema) {
      final s = InlineSchema.parse(value);
      if (s.error != null) {
        invalid = 'The JSON schema is not valid: ${s.error}';
      } else {
        _schema = s;
      }
    }
    if (match.usesPath && path.isEmpty) {
      invalid = 'Enter the JSON path to check, such as data.items[0].id.';
    }
  }

  final FlowMatch match;
  final String value;
  final String path;
  final String event;
  RegExp? _regex;
  InlineSchema? _schema;

  /// Why this step can never match, or null.
  String? invalid;

  /// Checks [m]. Only received messages are ever checked.
  MatchOutcome check(FlowMessage m) {
    if (invalid != null) return MatchOutcome.invalid(invalid!);
    if (m.direction != FlowDirection.received) return const MatchOutcome.miss();
    if (event.isNotEmpty && m.event != event) return const MatchOutcome.miss();
    return matchMessage(this, m.data)
        ? const MatchOutcome.hit()
        : const MatchOutcome.miss();
  }
}

/// Whether [data] passes the check of [e]. A new [FlowMatch] gets its case
/// here.
bool matchMessage(PreparedExpect e, String data) {
  switch (e.match) {
    case FlowMatch.any:
      return true;
    case FlowMatch.contains:
      return data.contains(e.value);
    case FlowMatch.equals:
      if (data == e.value) return true;
      final a = _tryJson(data);
      final b = _tryJson(e.value);
      return !identical(a, _notJson) &&
          !identical(b, _notJson) &&
          jsonEncode(_canonical(a)) == jsonEncode(_canonical(b));
    case FlowMatch.regex:
      return e._regex?.hasMatch(data) ?? false;
    case FlowMatch.jsonEquals:
      final json = _tryJson(data);
      if (identical(json, _notJson)) return false;
      final v = jsonAtPath(json, e.path);
      return jsonPathFound(v) && jsonValueEquals(v, e.value);
    case FlowMatch.jsonExists:
      final json = _tryJson(data);
      if (identical(json, _notJson)) return false;
      return jsonPathFound(jsonAtPath(json, e.path));
    case FlowMatch.jsonSchema:
      final schema = e._schema;
      if (schema == null) return false;
      final json = _tryJson(data);
      if (identical(json, _notJson)) return false;
      return schema.contract!
          .validateValue(json, schema.schema, path: 'message', maxViolations: 1)
          .isEmpty;
  }
}

/// Whether a JSON value equals [expected] as typed: strings as they are,
/// anything else as JSON (`1`, `true`, `null`, `{"a":1}`), ignoring
/// spacing and key order.
bool jsonValueEquals(Object? actual, String expected) {
  if (actual is String) return actual == expected;
  if (jsonEncode(actual) == expected) return true;
  final want = _tryJson(expected);
  if (identical(want, _notJson)) return false;
  return jsonEncode(_canonical(actual)) == jsonEncode(_canonical(want));
}

/// [v] as text for a message: strings as they are, anything else as JSON.
String jsonValueText(Object? v) => v is String ? v : jsonEncode(v);

const _notJson = Object();

Object? _tryJson(String s) {
  final t = s.trim();
  if (t.isEmpty) return _notJson;
  try {
    return jsonDecode(t);
  } on FormatException {
    return _notJson;
  }
}

/// [v] with map keys sorted, so equal JSON encodes equally.
Object? _canonical(Object? v) {
  if (v is Map) {
    final keys = v.keys.map((k) => '$k').toList()..sort();
    return {for (final k in keys) k: _canonical(v[k])};
  }
  if (v is List) return [for (final x in v) _canonical(x)];
  return v;
}

/// Values for [captures] read from [m]: the message text is the body, so
/// `body.token` and bare paths such as `data.id` work as for HTTP.
Map<String, String> captureFromMessage(
  Map<String, String> captures,
  FlowMessage m,
) => captureValues(
  captures,
  ResponseData(statusCode: 0, bodyBytes: utf8.encode(m.data)),
);

/// A one-line preview of [text] for step messages.
String previewText(String text, [int max = 80]) {
  final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return flat.length <= max ? flat : '${flat.substring(0, max - 1)}…';
}
