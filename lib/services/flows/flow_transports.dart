/// The connections a flow runs over: WebSocket and SSE (reusing the live
/// connection classes, so URLs, schemes, redirects and TLS follow the same
/// rules as the request views) and gRPC.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:grpc/grpc.dart' show GrpcError;

import '../../models/models.dart';
import '../grpc/descriptors.dart';
import '../grpc/grpc_config.dart';
import '../grpc/grpc_transport.dart';
import '../grpc/proto_json.dart';
import '../grpc/reflection_client.dart';
import '../protocols/live_connection.dart';
import '../protocols/sse_connection.dart';
import '../protocols/websocket_connection.dart';
import '../redact.dart' show Redactor;
import '../request_builder.dart';
import 'flow_engine.dart';
import 'flow_model.dart';

/// Shared by WebSocket and SSE: copies the connection's log into the
/// transcript as it grows and notices when the connection ends.
abstract class _LiveTransport<C extends LiveConnection> extends FlowTransport {
  _LiveTransport(this.connection);

  final C connection;
  FlowTranscript? _t;
  int _lastSeq = 0;
  bool _opened = false;
  String? _lastError;

  /// The SSE event name of a received entry, or null.
  String? eventOf(LogEntry e) => null;

  void attach(FlowTranscript t) {
    _t = t;
    connection.addListener(_changed);
  }

  void _changed() {
    final t = _t;
    if (t == null) return;
    for (final e in connection.log.entries) {
      if (e.seq <= _lastSeq) continue;
      _lastSeq = e.seq;
      final bytes = e.bytes;
      final data = bytes != null ? base64.encode(bytes) : e.text;
      switch (e.direction) {
        case Direction.sent:
          t.add(FlowDirection.sent, data, binary: bytes != null, size: e.size);
        case Direction.received:
          t.add(
            FlowDirection.received,
            data,
            event: eventOf(e),
            binary: bytes != null,
            size: e.size,
          );
        case Direction.system:
          if (e.isError) _lastError = e.text;
          t.note(e.text, error: e.isError);
      }
    }
    if (connection.state == LinkState.connected) _opened = true;
    if (_opened && connection.state == LinkState.idle) {
      t.end(closedReason());
    }
  }

  /// How the end of the connection is described in step failures.
  String closedReason();

  /// Throws when the connection did not open.
  void checkOpened() {
    if (!connection.isConnected && !_opened) {
      throw FlowError(_lastError ?? 'Could not connect.');
    }
  }

  @override
  Future<void> dispose() async {
    connection.removeListener(_changed);
    connection.close();
  }
}

/// A WebSocket flow connection.
class WebSocketFlowTransport extends _LiveTransport<WebSocketConnection> {
  WebSocketFlowTransport(this.config)
    : super(WebSocketConnection(logCapacity: 64));

  /// Built from the request after its pre-request scripts; reconnecting is
  /// turned off here.
  final WebSocketConfig config;

  @override
  Future<void> open(FlowTranscript transcript) async {
    attach(transcript);
    await connection.connect(
      WebSocketConfig(
        url: config.url,
        headers: config.headers,
        protocols: config.protocols,
        pingInterval: config.pingInterval,
        connectTimeout: config.connectTimeout,
        clientFactory: config.clientFactory,
      ),
    );
    checkOpened();
  }

  @override
  String closedReason() {
    final code = connection.closeCode;
    return code == null
        ? 'The connection closed'
        : 'The connection closed (code $code)';
  }

  @override
  Future<void> send(FlowStep step, String text) async {
    final Payload payload;
    try {
      payload = buildPayload(switch (step.payload) {
        FlowPayload.text => PayloadKind.text,
        FlowPayload.json => PayloadKind.json,
        FlowPayload.binary => PayloadKind.binary,
      }, text);
    } on FormatException catch (e) {
      throw FlowError(e.message);
    }
    try {
      connection.send(payload);
    } on StateError {
      throw const FlowError('Not sent: the connection is closed.');
    }
  }

  @override
  Future<void> close() => connection.disconnect();
}

/// A Server-Sent Events flow connection.
class SseFlowTransport extends _LiveTransport<SseConnection> {
  SseFlowTransport(this.config) : super(SseConnection(logCapacity: 64));

  final SseConfig config;

  @override
  String? eventOf(LogEntry e) => e.label;

  @override
  Future<void> open(FlowTranscript transcript) async {
    attach(transcript);
    await connection.start(
      SseConfig(
        url: config.url,
        method: config.method,
        headers: config.headers,
        body: config.body,
        autoReconnect: false,
        connectTimeout: config.connectTimeout,
        clientFactory: config.clientFactory,
      ),
    );
    checkOpened();
  }

  @override
  String closedReason() => 'The stream ended';

  @override
  Future<void> send(FlowStep step, String text) async =>
      throw const FlowError('Server-Sent Events streams cannot send.');

  @override
  Future<void> close() async => connection.stop();
}

/// A gRPC flow: one call of the request's method.
class GrpcFlowTransport extends FlowCallTransport {
  GrpcFlowTransport({
    required this.request,
    required this.vars,
    required this.verifySetting,
    this.readable,
  });

  /// The request after its pre-request scripts.
  final RequestModel request;

  /// Variables at the time the call starts (address, metadata, deadline).
  final Map<String, String> vars;

  /// The app's (or the request's) TLS setting; the request's own gRPC
  /// "verify" switch must also be on for certificates to be checked.
  final bool verifySetting;

  /// Where .proto files may be read from (see [loadProtoFiles]).
  final String Function(String path)? readable;

  GrpcConnection? _connection;
  GrpcInvocation? _call;
  MethodDescriptor? _method;
  DescriptorPool? _pool;
  FlowTranscript? _t;
  late GrpcConfig _cfg;
  GrpcStatus? _status;

  @override
  bool get streamsResponses => _method?.serverStreaming ?? false;

  @override
  GrpcStatus? get status => _status;

  @override
  Future<void> open(FlowTranscript transcript) async {
    _t = transcript;
    final GrpcConfig cfg;
    try {
      cfg = _cfg = GrpcConfig.of(request);
    } catch (e) {
      throw FlowError('The saved gRPC settings cannot be read: $e');
    }
    final verify = cfg.verify && verifySetting;
    final address = substituteVars(request.url, vars);
    final GrpcTarget target;
    try {
      target = GrpcTarget.parse(address, tlsDefault: cfg.tls);
    } on FormatException catch (e) {
      throw FlowError('Invalid server address: ${e.message}');
    }
    final tls = target.tls ?? cfg.tls;
    final conn = _connection = GrpcConnection(target, tls: tls, verify: verify);
    final metadata = cfg.resolvedMetadata(vars);
    final reflection = cfg.source == GrpcSchemaSource.reflection;
    transcript.note(
      reflection
          ? 'Loading services from $target by reflection'
          : 'Loading services from .proto files',
    );
    try {
      if (reflection) {
        _pool = await ReflectionClient(conn, metadata: metadata).load();
      } else {
        if (cfg.protoPaths.isEmpty && cfg.protoText.trim().isEmpty) {
          throw const FlowError(
            'Add .proto files or paste a .proto definition in the Proto tab '
            'first.',
          );
        }
        _pool = await loadProtoFiles(
          [for (final p in cfg.protoPaths) substituteVars(p, vars)],
          importPaths: [
            for (final p in cfg.importPaths) substituteVars(p, vars),
          ],
          text: cfg.protoText,
          readable: readable,
        );
      }
    } on FlowError {
      rethrow;
    } on GrpcError catch (e) {
      throw FlowError(
        'Could not load services: ${GrpcStatus(e.code).name}: '
        '${e.message ?? 'no details'}',
      );
    } on FileSystemException catch (e) {
      throw FlowError(
        'Could not read ${e.path ?? 'a .proto file'}: '
        '${e.osError?.message ?? e.message}',
      );
    } on RequestBuildException catch (e) {
      throw FlowError(e.message);
    } on ProtoSchemaException catch (e) {
      throw FlowError('Could not load services: $e');
    } on FormatException catch (e) {
      throw FlowError('Could not load services: ${e.message}');
    } on Exception catch (e) {
      throw FlowError('Could not load services: $e');
    }
    final method = _method = _pool!.findMethod(cfg.service, cfg.method);
    if (method == null) {
      throw FlowError(
        cfg.method.isEmpty
            ? 'Pick a service and a method in the request first.'
            : '${cfg.service}/${cfg.method} is not among the services the '
                  'server or the .proto files offer.',
      );
    }
    transcript.note(
      '${method.kind.label} call ${method.path} on $target '
      '(${tls ? 'TLS' : 'plaintext'}'
      '${cfg.deadlineMs > 0 ? ', deadline ${cfg.deadlineMs} ms' : ''})',
    );
    final call = _call = GrpcInvocation.start(
      connection: conn,
      method: method,
      codec: ProtoJsonCodec(_pool),
      onEvent: _onEvent,
      metadata: metadata,
      deadline: cfg.deadlineMs > 0
          ? Duration(milliseconds: cfg.deadlineMs)
          : null,
      emitDefaults: cfg.emitDefaults,
    );
    unawaited(
      call.done.then((s) {
        _status = s;
        transcript.end('The call ended with $s');
      }),
    );
  }

  void _onEvent(GrpcEvent e) {
    final t = _t;
    if (t == null) return;
    switch (e.kind) {
      case GrpcEventKind.sent || GrpcEventKind.received:
        t.add(
          e.kind == GrpcEventKind.sent
              ? FlowDirection.sent
              : FlowDirection.received,
          _compact(e.body ?? '{}'),
          size: e.size,
        );
      case GrpcEventKind.status:
        t.note('Status ${e.status}', error: !(e.status?.ok ?? true));
      case GrpcEventKind.error:
        t.note('${e.title}${e.body == null ? '' : '\n${e.body}'}', error: true);
      case GrpcEventKind.headers || GrpcEventKind.trailers:
        t.note('${e.title}${e.body == null ? '' : '\n${_masked(e.body!)}'}');
      case GrpcEventKind.info:
        t.note(e.title);
    }
  }

  /// `key: value` metadata lines with credential values (cookies, tokens)
  /// masked, as reports mask HTTP headers.
  static String _masked(String lines) => [
    for (final line in lines.split('\n'))
      if (line.indexOf(':') case final i when i > 0)
        '${line.substring(0, i)}: '
            '${Redactor.standard.headerValue(line.substring(0, i), line.substring(i + 1).trim())}'
      else
        line,
  ].join('\n');

  static String _compact(String json) {
    try {
      return jsonEncode(jsonDecode(json));
    } on FormatException {
      return json;
    }
  }

  @override
  Future<void> send(FlowStep step, String text) async {
    final call = _call!;
    final method = _method!;
    if (!method.clientStreaming && call.sentCount > 0) {
      throw FlowError(
        'A ${method.kind.label.toLowerCase()} call takes one request '
        'message; it was already sent.',
      );
    }
    if (!call.canSend) {
      throw const FlowError(
        'Not sent: the call has ended or its request stream is closed.',
      );
    }
    final Object? json;
    try {
      ProtoJsonCodec(_pool).encodeText(method.input, text); // validates
      json = text.trim().isEmpty ? <String, Object?>{} : jsonDecode(text);
    } on ProtoJsonException catch (e) {
      throw FlowError('The message does not fit ${method.input.name}: $e');
    } on FormatException catch (e) {
      throw FlowError('The message is not valid JSON: ${e.message}');
    }
    try {
      call.send(json);
    } on StateError {
      throw const FlowError('Not sent: the call has ended.');
    }
    if (!method.clientStreaming) call.end();
  }

  @override
  Future<void> sendSaved() => send(
    FlowStep(kind: FlowStepKind.send),
    substituteVars(_cfg.message, vars),
  );

  @override
  void halfClose() => _call?.end();

  @override
  Future<void> close() async => halfClose();

  @override
  Future<GrpcStatus?> waitForEnd(Duration timeout) async {
    final call = _call;
    if (call == null) return null;
    if (timeout <= Duration.zero) return _status;
    try {
      return await call.done.timeout(timeout);
    } on TimeoutException {
      return null;
    }
  }

  @override
  Future<void> cancel() async => _call?.cancel();

  @override
  Future<void> dispose() async {
    final call = _call;
    if (call != null && !call.finished) await call.cancel();
    final conn = _connection;
    _connection = null;
    if (conn != null) unawaited(conn.close().catchError((_) {}));
  }
}
