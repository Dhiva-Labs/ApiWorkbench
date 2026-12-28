import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/services/grpc/grpc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';

import 'support/grpc_echo.dart';

/// Answers echo.Echo/Repeat with the byte strings a test hands it, as they
/// are.
class _RawEcho extends Service {
  _RawEcho(List<List<int>> replies) {
    $addMethod(
      ServiceMethod<List<int>, List<int>>(
        'Repeat',
        (ServiceCall call, Future<List<int>> request) async* {
          await request;
          yield* Stream.fromIterable(replies);
        },
        false,
        true,
        (b) => b,
        (b) => b,
      ),
    );
  }

  @override
  String get $name => 'echo.Echo';
}

void main() {
  late DescriptorPool pool;
  late Server server;
  late GrpcConnection connection;
  late FakeReflection reflection;

  setUpAll(() async {
    pool = buildPool({'echo.proto': echoProto});
    reflection = FakeReflection('v1', pool.files);
    server = Server.create(services: [EchoService(pool), reflection]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    connection = GrpcConnection(
      GrpcTarget('127.0.0.1', server.port!),
      tls: false,
    );
  });

  tearDownAll(() async {
    await connection.close();
    await server.shutdown();
  });

  MethodDescriptor method(String name) => pool.findMethod('echo.Echo', name)!;

  GrpcInvocation start(
    String name,
    List<GrpcEvent> events, {
    Map<String, String> metadata = const {},
    Duration? deadline,
  }) => GrpcInvocation.start(
    connection: connection,
    method: method(name),
    codec: ProtoJsonCodec(pool),
    onEvent: events.add,
    metadata: metadata,
    deadline: deadline,
    emitDefaults: false,
  );

  test('unary call with metadata, headers and trailers', () async {
    final events = <GrpcEvent>[];
    final call = start('Say', events, metadata: {'x-token': 'abc'});
    call.send({'text': 'Ada'});
    call.end();
    final status = await call.done;
    expect(status.ok, isTrue);
    expect(events.map((e) => e.kind), [
      GrpcEventKind.sent,
      GrpcEventKind.headers,
      GrpcEventKind.received,
      GrpcEventKind.trailers,
      GrpcEventKind.status,
    ]);
    expect(events[1].body, contains('x-echo: abc'));
    expect(jsonDecode(events[2].body!), {
      'text': 'hello Ada',
      'at': '2026-10-31T12:00:00Z',
    });
    expect(events[3].body, 'x-done: yes');
    expect(events.last.title, 'Status 0 OK');
  });

  test('server streaming', () async {
    final events = <GrpcEvent>[];
    final call = start('Repeat', events);
    call.send({'text': 'hi', 'times': 3});
    call.end();
    await call.done;
    final received = events.where((e) => e.kind == GrpcEventKind.received);
    expect(received.map((e) => e.title), [
      'Received #1',
      'Received #2',
      'Received #3',
    ]);
    expect(received.map((e) => jsonDecode(e.body!)['index']), [null, 1, 2]);
    expect(call.receivedCount, 3);
  });

  test('client streaming', () async {
    final events = <GrpcEvent>[];
    final call = start('Collect', events);
    for (final t in ['a', 'b', 'c']) {
      call.send({'text': t});
    }
    expect(call.canSend, isTrue);
    call.end();
    expect(call.canSend, isFalse);
    final status = await call.done;
    expect(status.ok, isTrue);
    final reply = events.firstWhere((e) => e.kind == GrpcEventKind.received);
    expect(jsonDecode(reply.body!), {'text': 'a+b+c', 'index': 3});
    expect(events.map((e) => e.title), contains('Request stream ended'));
  });

  test('bidirectional streaming', () async {
    final events = <GrpcEvent>[];
    final got = StreamController<GrpcEvent>();
    final call = GrpcInvocation.start(
      connection: connection,
      method: method('Chat'),
      codec: ProtoJsonCodec(pool),
      onEvent: (e) {
        events.add(e);
        if (e.kind == GrpcEventKind.received) got.add(e);
      },
    );
    final replies = StreamIterator(got.stream);
    call.send({'text': 'one'});
    expect(await replies.moveNext(), isTrue);
    expect(jsonDecode(replies.current.body!)['text'], 're: one');
    call.send({'text': 'two'});
    expect(await replies.moveNext(), isTrue);
    // emitDefaults is on by default: index 1 shows, and so would 0.
    expect(jsonDecode(replies.current.body!), {'text': 're: two', 'index': 1});
    call.end();
    expect((await call.done).ok, isTrue);
    await replies.cancel();
  });

  test('error status, deadline and cancel', () async {
    final failed = start('Fail', []);
    failed.send({});
    failed.end();
    final status = await failed.done;
    expect(status.code, StatusCode.notFound);
    expect(status.name, 'NOT_FOUND');
    expect(status.message, 'no such thing');

    final slow = start('Slow', [], deadline: const Duration(milliseconds: 150));
    slow.send({});
    slow.end();
    expect((await slow.done).code, StatusCode.deadlineExceeded);

    final cancelled = start('Slow', []);
    cancelled.send({});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await cancelled.cancel();
    expect((await cancelled.done).code, StatusCode.cancelled);
  });

  test('a message that does not fit the schema is not sent', () async {
    final events = <GrpcEvent>[];
    final call = start('Say', events);
    expect(() => call.send({'txt': 'x'}), throwsA(isA<ProtoJsonException>()));
    expect(call.sentCount, 0);
    await call.cancel();
  });

  test('every reply that cannot be decoded is reported as an error', () async {
    final codec = ProtoJsonCodec(pool);
    final reply = pool.findMessage('echo.EchoReply')!;
    // Well-formed bytes whose Timestamp is far outside the range of dates.
    final at = ProtoWriter()
      ..tag(1, WireType.varint)
      ..varint(1000000000000000);
    final badDate =
        (ProtoWriter()
              ..tag(3, WireType.lengthDelimited)
              ..bytes(at.takeBytes()))
            .takeBytes();
    // A string field that claims more bytes than there are.
    final truncated = [0x0a, 0x05, 0x61];
    final raw = Server.create(
      services: [
        _RawEcho([
          codec.encode(reply, {'text': 'one'}),
          badDate,
          truncated,
          codec.encode(reply, {'text': 'four'}),
        ]),
      ],
    );
    await raw.serve(address: InternetAddress.loopbackIPv4, port: 0);
    final link = GrpcConnection(GrpcTarget('127.0.0.1', raw.port!), tls: false);
    addTearDown(() async {
      await link.close();
      await raw.shutdown();
    });
    final events = <GrpcEvent>[];
    final call = GrpcInvocation.start(
      connection: link,
      method: method('Repeat'),
      codec: codec,
      onEvent: events.add,
      emitDefaults: false,
    );
    call.send({'text': 'x'});
    call.end();
    final status = await call.done;
    expect(status.ok, isTrue);
    expect(
      [
        for (final e in events)
          if (e.kind == GrpcEventKind.received || e.kind == GrpcEventKind.error)
            e.title,
      ],
      [
        'Received #1',
        'Could not decode response #2',
        'Could not decode response #3',
        'Received #4',
      ],
    );
    final errors = events.where((e) => e.kind == GrpcEventKind.error).toList();
    expect(errors[0].body, contains(base64Encode(badDate)));
    expect(errors[0].size, badDate.length);
    expect(errors[1].body, contains('truncated'));
  });

  group('reflection', () {
    test('v1: lists services and fetches imports by file name', () async {
      final client = ReflectionClient(connection);
      final loaded = await client.load();
      expect(client.version, 'v1');
      expect(loaded.services.map((s) => s.fullName), ['echo.Echo']);
      final say = loaded.findMethod('echo.Echo', 'Say')!;
      expect(say.kind, CallKind.unary);
      expect(
        loaded.findMethod('echo.Echo', 'Chat')!.kind,
        CallKind.bidiStreaming,
      );
      expect(
        say.output.fieldByName('at')!.messageType!.fullName,
        'google.protobuf.Timestamp',
      );
      expect(reflection.requests, [
        'list_services',
        'symbol:echo.Echo',
        'file:google/protobuf/timestamp.proto',
      ]);

      // The reflected schema drives a real call.
      final events = <GrpcEvent>[];
      final call = GrpcInvocation.start(
        connection: connection,
        method: say,
        codec: ProtoJsonCodec(loaded),
        onEvent: events.add,
      );
      call.send(exampleJson(say.input));
      call.end();
      expect((await call.done).ok, isTrue);
      final reply = events.firstWhere((e) => e.kind == GrpcEventKind.received);
      expect(jsonDecode(reply.body!)['text'], 'hello text');
    });

    test('falls back to v1alpha, and reports servers without it', () async {
      final alpha = Server.create(
        services: [EchoService(pool), FakeReflection('v1alpha', pool.files)],
      );
      await alpha.serve(address: InternetAddress.loopbackIPv4, port: 0);
      final bare = Server.create(services: [EchoService(pool)]);
      await bare.serve(address: InternetAddress.loopbackIPv4, port: 0);
      final a = GrpcConnection(
        GrpcTarget('127.0.0.1', alpha.port!),
        tls: false,
      );
      final b = GrpcConnection(GrpcTarget('127.0.0.1', bare.port!), tls: false);
      try {
        final client = ReflectionClient(a);
        final loaded = await client.load();
        expect(client.version, 'v1alpha');
        expect(loaded.findService('echo.Echo'), isNotNull);

        await expectLater(
          ReflectionClient(b).load(),
          throwsA(
            isA<GrpcError>()
                .having((e) => e.code, 'code', StatusCode.unimplemented)
                .having(
                  (e) => e.message,
                  'message',
                  contains('does not support reflection'),
                ),
          ),
        );
      } finally {
        await a.close();
        await b.close();
        await alpha.shutdown();
        await bare.shutdown();
      }
    });
  });

  test('an unreachable server ends with UNAVAILABLE', () async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    final c = GrpcConnection(
      GrpcTarget('127.0.0.1', port),
      tls: false,
      connectTimeout: const Duration(seconds: 2),
    );
    final events = <GrpcEvent>[];
    final call = GrpcInvocation.start(
      connection: c,
      method: method('Say'),
      codec: ProtoJsonCodec(pool),
      onEvent: events.add,
      deadline: const Duration(seconds: 5),
    );
    call.send({'text': 'x'});
    call.end();
    expect((await call.done).code, StatusCode.unavailable);
    await c.close();
  });

  test('target parsing', () {
    GrpcTarget t(String s, {bool tls = false}) =>
        GrpcTarget.parse(s, tlsDefault: tls);
    expect(t('localhost:50051').toString(), 'localhost:50051');
    expect(t('localhost:50051').tls, isNull);
    expect(t('grpcs://api.example.com').port, 443);
    expect(t('grpcs://api.example.com').tls, isTrue);
    expect(t('http://h:8080/x').tls, isFalse);
    expect(t('h').port, 80);
    expect(t('h', tls: true).port, 443);
    expect(t('[::1]:9000').host, '::1');
    expect(t('[::1]:9000').toString(), '[::1]:9000');
    expect(
      () => t('localhost:99999'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          '"99999" is not a valid port (1 to 65535).',
        ),
      ),
    );
    expect(() => t(' '), throwsFormatException);
    expect(() => t('ftp://x:1'), throwsFormatException);
  });
}
