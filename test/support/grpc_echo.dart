import 'dart:async';
import 'dart:convert';

import 'package:api_workbench/services/grpc/grpc.dart';
import 'package:grpc/grpc.dart';

// A gRPC echo server on raw bytes, for tests of the gRPC client and of
// gRPC flows. Its schema is only known dynamically, like the app's.

const echoProto = '''
syntax = "proto3";
package echo;

import "google/protobuf/timestamp.proto";

message EchoRequest {
  string text = 1;
  int32 times = 2;
}

message EchoReply {
  string text = 1;
  int32 index = 2;
  google.protobuf.Timestamp at = 3;
}

service Echo {
  rpc Say(EchoRequest) returns (EchoReply);
  rpc Repeat(EchoRequest) returns (stream EchoReply);
  rpc Collect(stream EchoRequest) returns (EchoReply);
  rpc Chat(stream EchoRequest) returns (stream EchoReply);
  rpc Fail(EchoRequest) returns (EchoReply);
  rpc Slow(EchoRequest) returns (EchoReply);
}
''';

List<int> _id(List<int> b) => b;

/// The echo service on raw bytes: requests and replies go through our
/// codec, as the server side of a schema it only knows dynamically.
class EchoService extends Service {
  EchoService(this.pool) {
    void add(
      String name,
      Function handler,
      bool clientStream,
      bool serverStream,
    ) => $addMethod(
      ServiceMethod<List<int>, List<int>>(
        name,
        handler,
        clientStream,
        serverStream,
        _id,
        _id,
      ),
    );
    add('Say', _say, false, false);
    add('Repeat', _repeat, false, true);
    add('Collect', _collect, true, false);
    add('Chat', _chat, true, true);
    add('Fail', _fail, false, false);
    add('Slow', _slow, false, false);
  }

  final DescriptorPool pool;
  late final ProtoJsonCodec codec = ProtoJsonCodec(pool);
  late final MessageDescriptor request = pool.findMessage('echo.EchoRequest')!;
  late final MessageDescriptor reply = pool.findMessage('echo.EchoReply')!;

  @override
  String get $name => 'echo.Echo';

  Map<String, Object?> _decode(List<int> bytes) =>
      codec.decode(request, bytes) as Map<String, Object?>;

  Future<List<int>> _say(ServiceCall call, Future<List<int>> req) async {
    final r = _decode(await req);
    call.headers!['x-echo'] = call.clientMetadata!['x-token'] ?? '-';
    // A credential header, which reports must mask.
    call.headers!['set-cookie'] = 'sid=s3ss10n-cookie; Path=/';
    call.trailers!['x-done'] = 'yes';
    return codec.encode(reply, {
      'text': 'hello ${r['text']}',
      'at': '2026-10-31T12:00:00Z',
    });
  }

  Stream<List<int>> _repeat(ServiceCall call, Future<List<int>> req) async* {
    final r = _decode(await req);
    final times = r['times'] as int? ?? 1;
    for (var i = 0; i < times; i++) {
      yield codec.encode(reply, {'text': r['text'], 'index': i});
    }
  }

  Future<List<int>> _collect(ServiceCall call, Stream<List<int>> reqs) async {
    final texts = [await for (final b in reqs) _decode(b)['text']];
    return codec.encode(reply, {
      'text': texts.join('+'),
      'index': texts.length,
    });
  }

  Stream<List<int>> _chat(ServiceCall call, Stream<List<int>> reqs) async* {
    var i = 0;
    await for (final b in reqs) {
      yield codec.encode(reply, {
        'text': 're: ${_decode(b)['text']}',
        'index': i++,
      });
    }
  }

  Future<List<int>> _fail(ServiceCall call, Future<List<int>> req) async {
    await req;
    throw const GrpcError.notFound('no such thing');
  }

  Future<List<int>> _slow(ServiceCall call, Future<List<int>> req) async {
    await req;
    await Future<void>.delayed(const Duration(seconds: 3));
    return codec.encode(reply, {});
  }
}

/// A reflection service built with our codec. It sends only the file that
/// defines a symbol, so the client must ask for imports by file name.
class FakeReflection extends Service {
  FakeReflection(this.version, Map<String, ProtoFile> files) : _files = files {
    final schema = buildPool({
      'r.proto': builtInProtos['grpc/reflection/$version/reflection.proto']!,
      'd.proto': builtInProtos['google/protobuf/descriptor.proto']!,
    });
    codec = ProtoJsonCodec(schema);
    requestType = schema.findMessage(
      'grpc.reflection.$version.ServerReflectionRequest',
    )!;
    responseType = schema.findMessage(
      'grpc.reflection.$version.ServerReflectionResponse',
    )!;
    fileType = schema.findMessage('google.protobuf.FileDescriptorProto')!;
    $addMethod(
      ServiceMethod<List<int>, List<int>>(
        'ServerReflectionInfo',
        _info,
        true,
        true,
        _id,
        _id,
      ),
    );
  }

  final String version;
  final Map<String, ProtoFile> _files;
  late final ProtoJsonCodec codec;
  late final MessageDescriptor requestType;
  late final MessageDescriptor responseType;
  late final MessageDescriptor fileType;
  final requests = <String>[];

  @override
  String get $name => 'grpc.reflection.$version.ServerReflection';

  String _descriptor(ProtoFile f) =>
      base64Encode(codec.encode(fileType, protoFileToDescriptor(f)));

  Stream<List<int>> _info(ServiceCall call, Stream<List<int>> reqs) async* {
    await for (final bytes in reqs) {
      final r = codec.decode(requestType, bytes, protoNames: true) as Map;
      Map<String, Object?> answer;
      if (r.containsKey('list_services')) {
        requests.add('list_services');
        answer = {
          'list_services_response': {
            'service': [
              {'name': 'echo.Echo'},
              {'name': 'grpc.reflection.$version.ServerReflection'},
            ],
          },
        };
      } else if (r['file_containing_symbol'] case final String symbol) {
        requests.add('symbol:$symbol');
        final file = _files.values.firstWhere(
          (f) => f.services.any((s) => s.fullName == symbol),
        );
        answer = {
          'file_descriptor_response': {
            'file_descriptor_proto': [_descriptor(file)],
          },
        };
      } else if (r['file_by_filename'] case final String name) {
        requests.add('file:$name');
        final file = _files[name];
        answer = file == null
            ? {
                'error_response': {
                  'error_code': 5,
                  'error_message': '$name not found',
                },
              }
            : {
                'file_descriptor_response': {
                  'file_descriptor_proto': [_descriptor(file)],
                },
              };
      } else {
        answer = {
          'error_response': {'error_code': 12, 'error_message': 'unsupported'},
        };
      }
      yield codec.encode(responseType, {'original_request': r, ...answer});
    }
  }
}
