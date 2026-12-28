import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/prepared_request.dart';
import 'package:api_workbench/services/protocols/live_connection.dart';
import 'package:api_workbench/services/protocols/sse_connection.dart';
import 'package:flutter_test/flutter_test.dart';

import 'protocols_support.dart';

/// A client whose close() leaves its connections alone, so a response that
/// is being read ends when the server ends it, not when Stop is pressed.
class _LingeringClient implements HttpClient {
  final HttpClient inner = HttpClient();

  @override
  set connectionTimeout(Duration? value) => inner.connectionTimeout = value;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      inner.openUrl(method, url);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('SseParser', () {
    List<SseEvent> parse(Iterable<String> chunks, [SseParser? p]) {
      final parser = p ?? SseParser();
      return [for (final c in chunks) ...parser.add(c)];
    }

    test('parses data, event, id and retry fields', () {
      final events = parse([
        'id: 7\nevent: tick\nretry: 2500\ndata: hello\n\n',
      ]);
      expect(events, hasLength(1));
      expect(events.single.data, 'hello');
      expect(events.single.event, 'tick');
      expect(events.single.id, '7');
      expect(events.single.retry, 2500);
    });

    test('joins multi-line data with newlines', () {
      final events = parse(['data: one\ndata: two\ndata:\ndata: four\n\n']);
      expect(events.single.data, 'one\ntwo\n\nfour');
      expect(events.single.event, 'message');
    });

    test('removes only one leading space from a value', () {
      expect(parse(['data:  two spaces\n\n']).single.data, ' two spaces');
      expect(parse(['data:none\n\n']).single.data, 'none');
    });

    test('ignores comments, unknown fields and blocks without data', () {
      final comments = <String>[];
      final events = parse([
        ': keep-alive\nfoo: bar\n\nid: 3\n\ndata: x\n\n',
      ], SseParser(onComment: comments.add));
      expect(events.map((e) => e.data), ['x']);
      expect(comments, ['keep-alive']);
    });

    test('handles CRLF, CR and LF line ends, even split across chunks', () {
      final events = parse(['data: a\r\n\r\ndata: b\r\rdata: c\n\n']);
      expect(events.map((e) => e.data), ['a', 'b', 'c']);
      final split = parse(['data: a\r', '\n\r', '\ndata: b\n', '\n']);
      expect(split.map((e) => e.data), ['a', 'b']);
    });

    test('reassembles events split anywhere in the byte stream', () {
      const wire =
          'id: 1\nevent: e\ndata: first\ndata: line2\n\ndata: next\n\n';
      for (var cut = 1; cut < wire.length; cut++) {
        final events = parse([wire.substring(0, cut), wire.substring(cut)]);
        expect(events.map((e) => e.data), [
          'first\nline2',
          'next',
        ], reason: 'cut at $cut');
        expect(events.first.id, '1');
      }
    });

    test('drops a byte order mark and remembers the last id', () {
      final p = SseParser();
      final events = parse(['﻿data: x\nid: 9\n\ndata: y\n\n'], p);
      expect(events.map((e) => e.data), ['x', 'y']);
      expect(events.first.id, '9');
      expect(events.last.id, isNull);
      expect(p.lastEventId, '9');
    });

    test(
      'a field without a colon has an empty value; bad retry is ignored',
      () {
        final retries = <Duration>[];
        final events = parse([
          'data\n\ndata: z\nretry: soon\nretry: 100\n\n',
        ], SseParser(onRetry: retries.add));
        expect(events.map((e) => e.data), ['', 'z']);
        expect(retries, [const Duration(milliseconds: 100)]);
      },
    );

    test('an unfinished event at the end is not delivered', () {
      expect(parse(['data: partial\n']), isEmpty);
    });

    test('a line past the limit stops the parser, keeping earlier events', () {
      final p = SseParser(maxLine: 16);
      // Exactly at the limit is fine.
      expect(parse(['data: 0123456789\n\n'], p).single.data, '0123456789');
      expect(p.failure, isNull);
      final events = parse(['data: ok\n\n', 'x' * 10, 'x' * 10], p);
      expect(events.map((e) => e.data), ['ok']);
      expect(p.failure, contains('line longer than 16 characters'));
      // Nothing more is taken in.
      expect(parse(['\ndata: late\n\n'], p), isEmpty);
    });

    test('an event past the limit stops the parser', () {
      final p = SseParser(maxEvent: 20);
      // 9 + 9 characters and the two newlines that join them.
      expect(
        parse(['data: 123456789\ndata: 123456789\n\n'], p).single.data,
        '123456789\n123456789',
      );
      // The count starts again with each event.
      expect(parse(['data: 123456789\n\n'], p), hasLength(1));
      expect(p.failure, isNull);
      expect(
        parse(['data: 123456789\ndata: 123456789\ndata: 1\n\n'], p),
        isEmpty,
      );
      expect(p.failure, contains('event longer than 20 characters'));
    });

    test('the default limits are 1 MiB a line and 8 MiB an event', () {
      expect(SseParser().maxLine, 1024 * 1024);
      expect(SseParser().maxEvent, 8 * 1024 * 1024);
    });
  });

  group('SSE against a local server', () {
    late HttpServer server;
    late int port;
    final requests = <HttpRequest>[];
    final bodies = <String>[];
    var streamHits = 0;
    // Completed by a test to let the /hang404 body finish.
    var hang = Completer<void>();

    setUp(() async {
      requests.clear();
      bodies.clear();
      streamHits = 0;
      hang = Completer<void>();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) async {
        requests.add(req);
        final res = req.response;
        if (req.uri.path == '/missing') {
          res.statusCode = 404;
          res.write('nothing here');
          await res.close();
          return;
        }
        if (req.uri.path == '/hang404') {
          // A 404 whose body finishes only when the test says so.
          res.statusCode = 404;
          res.bufferOutput = false;
          res.write('still writ');
          await res.flush();
          await hang.future;
          res.write('ing');
          await res.close();
          return;
        }
        bodies.add(await utf8.decoder.bind(req).join());
        res.headers.contentType = ContentType('text', 'event-stream');
        res.bufferOutput = false;
        if (req.uri.path == '/empty') {
          // 200, then the stream ends without a single event.
          await res.close();
          return;
        }
        if (req.uri.path == '/zero') {
          res.write('retry: 0\ndata: tick\n\n');
          await res.close();
          return;
        }
        if (req.uri.path == '/flood') {
          // More than a megabyte without a line break.
          res.write('data: fine\n\n');
          final block = 'x' * (64 * 1024);
          for (var i = 0; i < 20; i++) {
            res.write(block);
          }
          await res.flush();
          await Future<void>.delayed(const Duration(seconds: 30));
          return;
        }
        if (req.uri.path == '/resume') {
          streamHits++;
          if (streamHits == 1) {
            res.write('retry: 1100\nid: 41\ndata: first\n\n');
            await res.flush();
            // Split the next event across two writes, then drop the stream.
            res.write('id: 42\ndata: sec');
            await res.flush();
            await Future<void>.delayed(const Duration(milliseconds: 20));
            res.write('ond\ndata: line\n\n');
            await res.close();
          } else {
            res.write(
              'data: resumed from ${req.headers.value('last-event-id')}\n\n',
            );
            await res.flush();
            // Keep this one open.
            await Future<void>.delayed(const Duration(seconds: 30));
          }
          return;
        }
        res.write(': hello\nevent: greet\nid: a1\ndata: {"n":1}\n\n');
        res.write('data: plain\n\n');
        await res.flush();
        if (req.uri.path == '/finite') await res.close();
        await Future<void>.delayed(const Duration(seconds: 30));
      });
    });

    tearDown(() => server.close(force: true));

    SseConfig config(
      String path, {
      String method = 'GET',
      String body = '',
      bool auto = true,
      List<MapEntry<String, String>> headers = const [],
    }) => SseConfig(
      url: Uri.parse('http://127.0.0.1:$port$path'),
      method: method,
      body: body,
      headers: headers,
      autoReconnect: auto,
      defaultRetry: const Duration(milliseconds: 30),
      showComments: true,
    );

    test('streams events with their id, name and data', () async {
      final c = SseConnection();
      await c.start(config('/stream'));
      await waitFor(
        () =>
            c.log.entries
                .where((e) => e.direction == Direction.received)
                .length >=
            3,
      );
      final events = c.log.entries
          .where((e) => e.direction == Direction.received)
          .toList();
      expect(events[0].label, 'comment');
      expect(events[1].label, 'greet');
      expect(events[1].meta['id'], 'a1');
      expect(events[1].text, '{"n":1}');
      expect(events[1].prettyText, contains('"n": 1'));
      expect(events[2].label, 'message');
      expect(events[2].text, 'plain');
      expect(c.state, LinkState.connected);
      expect(c.lastEventId, 'a1');
      expect(requests.single.headers.value('accept'), 'text/event-stream');
      c.stop();
      expect(c.state, LinkState.idle);
      c.close();
    });

    test('streams through the client the app provides', () async {
      var built = 0;
      final c = SseConnection();
      await c.start(
        SseConfig(
          url: Uri.parse('http://127.0.0.1:$port/stream'),
          clientFactory: () {
            built++;
            return HttpClient();
          },
        ),
      );
      await waitFor(() => c.log.entries.any((e) => e.text == 'plain'));
      expect(built, 1);
      c.close();
    });

    test('sends request headers', () async {
      final c = SseConnection();
      await c.start(
        config('/stream', headers: [const MapEntry('X-Key', 'abc')]),
      );
      await waitFor(() => requests.isNotEmpty);
      expect(requests.single.headers.value('x-key'), 'abc');
      c.close();
    });

    test('reconnects with Last-Event-ID after the retry delay', () async {
      final c = SseConnection();
      await c.start(config('/resume'));
      await waitFor(
        () => c.log.entries.any((e) => e.text.startsWith('resumed from')),
        reason: 'resumed event',
      );
      expect(
        c.log.entries.any(
          (e) => e.text == 'second\nline' && e.meta['id'] == '42',
        ),
        isTrue,
      );
      expect(requests, hasLength(2));
      expect(requests.first.headers.value('last-event-id'), isNull);
      expect(requests.last.headers.value('last-event-id'), '42');
      expect(c.log.entries.any((e) => e.text == 'resumed from 42'), isTrue);
      expect(c.retry, const Duration(milliseconds: 1100));
      c.close();
    });

    test('retry: 0 still waits a second before reconnecting', () async {
      final c = SseConnection();
      final watch = Stopwatch()..start();
      await c.start(config('/zero'));
      await waitFor(() => requests.length >= 2, reason: 'second request');
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(950));
      expect(c.retry, minSseRetry);
      expect(
        c.log.entries.any((e) => e.text == 'Reconnecting in 1000 ms'),
        isTrue,
      );
      c.close();
    });

    test('a short retry setting is raised to a second as well', () async {
      final c = SseConnection();
      await c.start(config('/finite'));
      await waitFor(() => c.state == LinkState.reconnecting);
      expect(c.retry, minSseRetry);
      // Not yet: the 30 ms the request asked for has long passed.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(requests, hasLength(1));
      c.close();
    });

    test(
      'connections that deliver nothing run into the reconnect limit',
      () async {
        final c = SseConnection();
        await c.start(
          SseConfig(
            url: Uri.parse('http://127.0.0.1:$port/empty'),
            defaultRetry: const Duration(milliseconds: 30),
            maxReconnects: 2,
          ),
        );
        await waitFor(() => c.state == LinkState.idle, reason: 'gave up');
        expect(requests, hasLength(3));
        expect(c.log.entries.last.text, 'Gave up after 2 reconnects');
        expect(c.log.entries.last.isError, isTrue);
        c.close();
      },
    );

    test('a connection that delivers an event resets the count', () async {
      final c = SseConnection();
      await c.start(
        SseConfig(
          url: Uri.parse('http://127.0.0.1:$port/finite'),
          defaultRetry: const Duration(milliseconds: 30),
          maxReconnects: 1,
        ),
      );
      // Each connection gets events, so one reconnect at a time is enough.
      await waitFor(() => requests.length >= 3, reason: 'third request');
      expect(c.log.entries.any((e) => e.text.startsWith('Gave up')), isFalse);
      c.close();
    });

    test('a body without line breaks ends the stream with an error', () async {
      final c = SseConnection();
      await c.start(config('/flood'));
      await waitFor(() => c.state == LinkState.idle, reason: 'stream closed');
      expect(c.log.entries.any((e) => e.text == 'fine'), isTrue);
      final err = c.log.entries.last;
      expect(err.isError, isTrue);
      expect(err.text, contains('line longer than 1048576 characters'));
      // Not retried: the same body would come back.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, hasLength(1));
      expect(c.state, LinkState.idle);
      c.close();
    });

    test('without auto-reconnect the stream ends and stays ended', () async {
      final c = SseConnection();
      await c.start(config('/finite', auto: false));
      await waitFor(() => c.state == LinkState.idle);
      expect(requests, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, hasLength(1));
      c.close();
    });

    test('Stop cancels a pending reconnect', () async {
      final c = SseConnection();
      await c.start(
        SseConfig(
          url: Uri.parse('http://127.0.0.1:$port/finite'),
          defaultRetry: const Duration(seconds: 5),
        ),
      );
      await waitFor(() => c.state == LinkState.reconnecting);
      c.stop();
      expect(c.state, LinkState.idle);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, hasLength(1));
      c.close();
    });

    test('POST sends the body', () async {
      final c = SseConnection();
      await c.start(config('/stream', method: 'POST', body: '{"prompt":"hi"}'));
      await waitFor(() => bodies.isNotEmpty);
      expect(requests.single.method, 'POST');
      expect(bodies.single, '{"prompt":"hi"}');
      expect(requests.single.headers.contentType?.mimeType, 'application/json');
      c.close();
    });

    test('a POST is not sent again when its stream ends', () async {
      final c = SseConnection();
      await c.start(
        SseConfig.fromRequest(
          RequestModel(
            kind: RequestKind.sse,
            method: 'POST',
            url: 'http://127.0.0.1:$port/finite',
            body: '{"prompt":"hi"}',
          ),
          {},
        ),
      );
      await waitFor(() => c.state == LinkState.idle, reason: 'stream over');
      expect(
        c.log.entries.any((e) => e.text.startsWith('Reconnecting')),
        false,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, hasLength(1));
      c.close();
    });

    test('a POST is sent again when reconnecting was switched on', () async {
      final c = SseConnection();
      await c.start(
        SseConfig.fromRequest(
          RequestModel(
            kind: RequestKind.sse,
            method: 'POST',
            url: 'http://127.0.0.1:$port/finite',
            body: '{"prompt":"hi"}',
            protocolConfig: {'reconnect': true, 'defaultRetryMs': 10},
          ),
          {},
        ),
      );
      await waitFor(() => requests.length >= 2, reason: 'second request');
      expect(bodies, ['{"prompt":"hi"}', '{"prompt":"hi"}']);
      c.close();
    });

    test('Stop then Start while an error body is read keeps the new '
        'connection', () async {
      final slow = _LingeringClient();
      addTearDown(() => slow.inner.close(force: true));
      final c = SseConnection();
      final first = c.start(
        SseConfig(
          url: Uri.parse('http://127.0.0.1:$port/hang404'),
          clientFactory: () => slow,
        ),
      );
      await waitFor(() => c.statusCode == 404, reason: '404 received');
      c.stop();
      await c.start(config('/stream'));
      await waitFor(() => c.log.entries.any((e) => e.text == 'plain'));
      // Only now does the first attempt finish reading its error body.
      hang.complete();
      await first;
      expect(c.state, LinkState.connected);
      expect(c.log.entries.any((e) => e.isError), isFalse);
      // Stop still acts on the new connection.
      c.stop();
      expect(c.log.entries.last.text, 'Stopped');
      c.close();
    });

    test('a 404 is reported and not retried', () async {
      final c = SseConnection();
      await c.start(config('/missing'));
      expect(c.state, LinkState.idle);
      expect(c.statusCode, 404);
      final err = c.log.entries.last;
      expect(err.isError, isTrue);
      expect(err.text, contains('404'));
      expect(err.text, contains('nothing here'));
      c.close();
    });

    test('connection refused is reported', () async {
      final dead = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = dead.port;
      await dead.close(force: true);
      final c = SseConnection();
      await c.start(
        SseConfig(
          url: Uri.parse('http://127.0.0.1:$deadPort/'),
          autoReconnect: false,
        ),
      );
      expect(c.state, LinkState.idle);
      expect(c.log.entries.any((e) => e.isError), isTrue);
      c.close();
    });
  });

  group('SSE config', () {
    test('builds from a request with variables, params and headers', () {
      final r = RequestModel(
        kind: RequestKind.sse,
        method: 'POST',
        url: '{{host}}/events',
        params: [KV(key: 'topic', value: 'a b')],
        headers: [KV(key: 'Authorization', value: 'Bearer {{t}}')],
        body: '{"q":"{{q}}"}',
        protocolConfig: {'autoReconnect': false, 'defaultRetryMs': 1500},
      );
      final c = SseConfig.fromRequest(r, {
        'host': 'http://h.test',
        't': 'k',
        'q': 'x',
      });
      expect(c.url.toString(), 'http://h.test/events?topic=a%20b');
      expect(c.method, 'POST');
      expect(c.headers.single.value, 'Bearer k');
      expect(c.body, '{"q":"x"}');
      expect(c.autoReconnect, isFalse);
      expect(c.defaultRetry, const Duration(milliseconds: 1500));
    });

    test('without a choice only GET reconnects', () {
      SseConfig build(String method, [Map<String, dynamic>? protocol]) =>
          SseConfig.fromRequest(
            RequestModel(
              kind: RequestKind.sse,
              method: method,
              url: 'http://h.test',
              protocolConfig: protocol,
            ),
            {},
          );
      expect(build('GET').autoReconnect, isTrue);
      expect(build('POST').autoReconnect, isFalse);
      // Settings saved without touching the switch do not count as a choice.
      expect(build('POST', {'defaultRetryMs': 10}).autoReconnect, isFalse);
      expect(build('POST', {'reconnect': true}).autoReconnect, isTrue);
      expect(build('GET', {'reconnect': false}).autoReconnect, isFalse);
      // What earlier versions saved: `true` came with any setting, so it is
      // no choice; `false` had to be chosen.
      expect(build('POST', {'autoReconnect': true}).autoReconnect, isFalse);
      expect(build('GET', {'autoReconnect': true}).autoReconnect, isTrue);
      expect(build('GET', {'autoReconnect': false}).autoReconnect, isFalse);
      expect(
        build('POST', {'autoReconnect': true, 'reconnect': true}).autoReconnect,
        isTrue,
      );
      // A config built by hand follows the same rule.
      final url = Uri.parse('http://h.test');
      expect(SseConfig(url: url).autoReconnect, isTrue);
      expect(SseConfig(url: url, method: 'POST').autoReconnect, isFalse);
      expect(
        SseConfig(url: url, method: 'POST', autoReconnect: true).autoReconnect,
        isTrue,
      );
    });

    test('GET never sends a body; other methods fall back to GET', () {
      final c = SseConfig.fromRequest(
        RequestModel(
          kind: RequestKind.sse,
          method: 'PUT',
          url: 'http://h.test',
          body: 'x',
        ),
        {},
      );
      expect(c.method, 'GET');
      expect(c.body, '');
    });

    test('rejects non-HTTP schemes', () {
      expect(
        () => SseConfig.fromRequest(
          RequestModel(kind: RequestKind.sse, url: 'ws://h.test'),
          {},
        ),
        throwsA(isA<RequestBuildException>()),
      );
    });

    test('settings round trip', () {
      final s = SseSettings(
        autoReconnect: false,
        defaultRetryMs: 10,
        maxReconnects: 3,
        showComments: true,
      );
      final back = SseSettings.fromJson(
        jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>,
      );
      expect(back.autoReconnect, isFalse);
      expect(back.defaultRetryMs, 10);
      expect(back.maxReconnects, 3);
      expect(back.showComments, isTrue);
    });

    test('reconnecting is saved only once it was chosen', () {
      final fresh = SseSettings.fromJson({});
      expect(fresh.autoReconnect, isNull);
      expect(fresh.reconnectsFor('GET'), isTrue);
      expect(fresh.reconnectsFor('get'), isTrue);
      expect(fresh.reconnectsFor('POST'), isFalse);
      // Saving another setting must not turn "no choice" into a choice.
      fresh.showComments = true;
      expect(fresh.toJson().containsKey('reconnect'), isFalse);
      expect(fresh.toJson().containsKey('autoReconnect'), isFalse);
      fresh.autoReconnect = true;
      final back = SseSettings.fromJson(
        jsonDecode(jsonEncode(fresh.toJson())) as Map<String, dynamic>,
      );
      expect(back.autoReconnect, isTrue);
      expect(back.reconnectsFor('POST'), isTrue);
      // A value of the wrong type is no choice either.
      expect(SseSettings.fromJson({'reconnect': 'yes'}).autoReconnect, null);
      // A newer choice wins over what an earlier version left behind.
      expect(
        SseSettings.fromJson({
          'autoReconnect': false,
          'reconnect': true,
        }).autoReconnect,
        isTrue,
      );
    });
  });
}
