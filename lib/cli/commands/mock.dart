import 'dart:async';
import 'dart:io';

import '../../services/mock/mock_server.dart';
import '../../services/mock/mock_table.dart';
import '../errors.dart';
import '../loader.dart';
import '../options.dart';
import '../version.dart';

/// `apiworkbench-cli mock`: serves a collection's saved examples until the
/// process is interrupted (or [stop] completes). Returns the exit code: 0
/// stopped, 1 when the input cannot be read, has nothing to serve, or the
/// port cannot be opened.
///
/// The collection is read once and only its route table is kept: scripts,
/// descriptions and everything else in the file are let go before the
/// server starts.
Future<int> runMock(
  MockOptions o, {
  required StringSink out,
  required StringSink err,
  Future<void>? stop,
}) async {
  final MockTable table;
  try {
    table = await _table(o, err);
  } on InputError catch (e) {
    err.writeln('$cliName: ${e.message}');
    return 1;
  }
  if (table.routes.isEmpty) {
    err.writeln(
      '$cliName: "${table.collectionName}" has nothing to serve: none of its '
      'requests has a saved response example.',
    );
    return 1;
  }

  final MockServer server;
  try {
    server = await MockServer.start(
      table,
      config: MockServerConfig(
        port: o.port,
        lan: o.lan,
        cors: o.cors,
        delayMs: o.delayMs,
        // The command line prints each request; it keeps no history.
        logSize: 1,
      ),
    );
  } on SocketException catch (e) {
    err.writeln(
      '$cliName: Cannot listen on port ${o.port}: '
      '${e.osError?.message ?? e.message}. Choose another with --port.',
    );
    return 1;
  }

  out.writeln(
    'Mock server for "${table.collectionName}": ${table.routes.length} '
    '${table.routes.length == 1 ? 'route' : 'routes'}, ${table.replyCount} '
    '${table.replyCount == 1 ? 'example' : 'examples'}',
  );
  for (final r in table.routes) {
    out.writeln(
      '  ${r.method.padRight(7)} ${r.pattern}'
      '${r.replies.length > 1 ? '  (${r.replies.length} examples)' : ''}',
    );
  }
  if (table.skipped.isNotEmpty) {
    final noExample = table.skipped
        .where((s) => s.reason == 'no saved example')
        .length;
    final other = table.skipped.length - noExample;
    out.writeln(
      'Left out: '
      '${[if (noExample > 0) '$noExample without a saved example', if (other > 0) '$other that are not HTTP requests'].join(', ')}.',
    );
  }
  out.writeln(
    'Listening on ${server.localUrl}'
    '${o.lan ? ' and on this machine\'s network addresses' : ' (this machine only)'}. '
    'Press Ctrl+C to stop.',
  );

  if (!o.quiet) {
    server.onHit = (h) {
      final ms = (h.micros / 1000).toStringAsFixed(1);
      out.writeln(
        '${h.method} ${h.path} -> ${h.status}'
        '${h.reply == null ? '' : ' "${h.reply}"'} ($ms ms)',
      );
    };
  }

  final done = Completer<void>();
  final subs = <StreamSubscription<ProcessSignal>>[];
  if (stop != null) {
    unawaited(
      stop.whenComplete(() {
        if (!done.isCompleted) done.complete();
      }),
    );
  } else {
    void end(ProcessSignal _) {
      if (!done.isCompleted) done.complete();
    }

    subs.add(ProcessSignal.sigint.watch().listen(end));
    // Windows has no SIGTERM to watch.
    if (!Platform.isWindows) {
      subs.add(ProcessSignal.sigterm.watch().listen(end));
    }
  }
  await done.future;
  for (final s in subs) {
    await s.cancel();
  }
  await server.stop();
  out.writeln(
    'Stopped after ${server.total} '
    '${server.total == 1 ? 'request' : 'requests'}.',
  );
  return 0;
}

// Its own function, so that the loaded collection is unreachable (and can
// be collected) once the table is built.
Future<MockTable> _table(MockOptions o, StringSink err) async {
  final loaded = await loadMock(o);
  for (final n in loaded.specNotes) {
    err.writeln('$cliName: ${o.file}: $n');
  }
  return MockTable.compile(loaded.collection, loaded.vars);
}
