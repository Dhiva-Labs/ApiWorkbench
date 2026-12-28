import 'dart:io';

import '../models/models.dart';
import '../services/cookie_store.dart';
import '../services/http_service.dart';
import '../services/request_builder.dart' show FileReadPolicy;
import '../services/scripting/engine_factory.dart';
import '../services/scripting/script_engine.dart';
import 'commands/docs.dart';
import 'commands/mock.dart';
import 'contract.dart';
import 'errors.dart';
import 'loader.dart';
import 'options.dart';
import 'report.dart';
import 'reporter_cli.dart';
import 'reporter_html.dart';
import 'reporter_json.dart';
import 'reporter_junit.dart';
import 'reporter_summary.dart';
import 'runner.dart';
import 'version.dart';

export 'version.dart' show cliName, cliVersion;

/// Runs `apiworkbench-cli` with [args] and returns the exit code: 0 when
/// everything passed, 1 when a request or test failed, 2 for wrong
/// arguments or unreadable files.
///
/// `mock` serves until the process is interrupted, or until [stop]
/// completes when one is given (tests).
///
/// [out] and [err] default to stdout and stderr. [engineFactory] makes the
/// script engine (default: this platform's, which may be none). [env] is the
/// process environment (`NO_COLOR`, `WT_SESSION`). [isTerminal] tells the cli
/// reporter that [out] is a terminal that understands colors.
Future<int> runCli(
  List<String> args, {
  StringSink? out,
  StringSink? err,
  ScriptEngine? Function()? engineFactory,
  Map<String, String>? env,
  bool? isTerminal,
  Future<void>? stop,
}) async {
  final stdoutSink = out ?? stdout;
  final stderrSink = err ?? stderr;
  try {
    final cmd = parseCommandLine(args);
    switch (cmd) {
      case ShowHelp(:final text):
        stdoutSink.write(text);
        return 0;
      case ShowVersion():
        stdoutSink.writeln(cliVersion);
        return 0;
      case Docs(:final options):
        return await runDocs(options, out: stdoutSink, err: stderrSink);
      case Mock(:final options):
        return await runMock(
          options,
          out: stdoutSink,
          err: stderrSink,
          stop: stop,
        );
      case Run(:final options):
        final environment = env ?? Platform.environment;
        final terminal =
            isTerminal ??
            (out == null && stdout.hasTerminal && stdout.supportsAnsiEscapes);
        // Request bodies read files only inside the working directory.
        return await _filePolicy(options).run(
          () => _run(
            options,
            out: stdoutSink,
            err: stderrSink,
            engineFactory: engineFactory ?? createScriptEngine,
            env: environment,
            color:
                options.color &&
                terminal &&
                (environment['NO_COLOR'] ?? '').isEmpty,
            unicode:
                !Platform.isWindows ||
                environment.containsKey('WT_SESSION') ||
                environment.containsKey('TERM_PROGRAM'),
          ),
        );
    }
  } on UsageError catch (e) {
    stderrSink.writeln('$cliName: ${e.message}');
    stderrSink.writeln("Run '$cliName --help' for usage.");
    return 2;
  } on InputError catch (e) {
    stderrSink.writeln('$cliName: ${e.message}');
    return 2;
  } catch (e) {
    // Anything else (a file no importer expected, a bug) would end the
    // program with a stack trace and exit code 255, which CI reads as a
    // crash. One line and the "could not run" code instead.
    stderrSink.writeln(
      '$cliName: unexpected error: ${'$e'.trim().split('\n').first}',
    );
    return 2;
  }
}

Future<int> _run(
  RunOptions o, {
  required StringSink out,
  required StringSink err,
  required ScriptEngine? Function() engineFactory,
  required Map<String, String> env,
  required bool color,
  required bool unicode,
}) async {
  final input = await loadRun(o);
  for (final n in input.specNotes) {
    err.writeln('$cliName: ${o.file}: $n');
  }

  if (input.fromOpenApi) {
    err.writeln(
      '$cliName: ${o.file} is an OpenAPI document, so the requests come from '
      "the spec's examples; set {{baseUrl}} and other variables with "
      '--env-var.',
    );
  }

  // With --no-scripts the scripts are left out on purpose, so no engine
  // is started.
  final engine = o.noScripts ? null : engineFactory();
  final warnings = <String>[];
  if (engine == null && _hasScripts(input)) {
    if (!o.noScripts) {
      // Skipping the scripts would skip their tests, and the run would pass
      // having checked nothing.
      final why = scriptEngineProblem();
      throw InputError(
        'This collection has scripts, but the script engine cannot start'
        '${why == null ? '.' : ': $why'} Pass --no-scripts to run without '
        'the scripts.',
      );
    }
    final w =
        'warning: this collection has scripts, which are skipped '
        '(--no-scripts), so their tests are not checked.';
    warnings.add(w);
    err.writeln(w);
  }
  final contract = await loadRunContract(
    o,
    input,
    warnings: warnings,
    err: err,
  );

  // The same transport as the app, with its defaults; TLS and timeouts
  // follow the options. Cookies live for this run only.
  final timeout = o.timeoutRequestMs;
  final http = HttpService()
    ..configure(
      timeout == null
          ? AppSettings(verifySsl: !o.insecure)
          : AppSettings(
              verifySsl: !o.insecure,
              // The run loop enforces the exact limit; these only keep the
              // transport from giving up earlier.
              connectTimeoutS: (timeout / 1000).ceil() + 1,
              receiveTimeoutS: (timeout / 1000).ceil() + 1,
            ),
    )
    ..cookieJar = PersistentCookieJar();

  final reporter = o.reporters.contains('cli')
      ? CliReporter(out, color: color, unicode: unicode, verbose: o.verbose)
      : null;
  reporter?.start(
    input.collection.name,
    environment: input.environmentName,
    rows: input.data.length,
  );

  final RunReport report;
  try {
    report =
        await CliRunner(
          http,
          engine: engine,
          secrets: _secrets(input),
          contract: contract,
          checkContract: o.contract,
        ).run(
          input,
          RunSettings(
            iterationCount: o.iterationCount,
            delay: Duration(milliseconds: o.delayRequestMs),
            timeout: timeout == null ? null : Duration(milliseconds: timeout),
            bail: o.bail,
          ),
          onIteration: reporter?.iteration,
          onStep: reporter?.step,
          warnings: warnings,
        );
  } finally {
    engine?.dispose();
    http.dispose();
  }

  final wrote = <String>[];
  Object? writeError;
  final secrets = _secrets(input);
  // The job summary goes to the CI's summary file when it names one.
  final stepSummary = (env['GITHUB_STEP_SUMMARY'] ?? '').trim();
  for (final name in o.reporters) {
    if (name == 'cli') continue;
    final explicit = o.exports[name];
    final append =
        name == 'summary' && explicit == null && stepSummary.isNotEmpty;
    final path =
        explicit ??
        (append ? stepSummary : _defaultPath(name, report.startedAt));
    try {
      final text = switch (name) {
        'json' => renderJson(report),
        'junit' => renderJunit(report),
        'summary' => renderSummary(report, secrets: secrets),
        _ => renderHtml(report),
      };
      final file = File(path);
      file.parent.createSync(recursive: true);
      if (append) {
        file.writeAsStringSync(text, mode: FileMode.append);
      } else {
        file.writeAsStringSync(text);
      }
      wrote.add(
        append
            ? 'Appended the summary to $path'
            : 'Wrote the $name report to $path',
      );
    } on FileSystemException catch (e) {
      writeError =
          'Cannot write the $name report to $path: '
          '${e.osError?.message ?? e.message}.';
      err.writeln('$cliName: $writeError');
    }
  }

  if (reporter != null) {
    reporter.finish(report, wrote: wrote);
  } else {
    // With only file reporters, say where the default-named files went.
    for (final w in wrote) {
      if (o.exports.length < o.reporters.length) err.writeln(w);
    }
  }
  if (writeError != null) return 2;
  return report.exitCode;
}

/// Where request bodies may read files from: `--working-dir` (default:
/// the current directory), or anywhere with `--insecure-file-read`.
FileReadPolicy _filePolicy(RunOptions o) {
  final dir = o.workingDir ?? Directory.current.path;
  if (!Directory(dir).existsSync()) {
    throw InputError('The working directory $dir does not exist.');
  }
  return FileReadPolicy(dir, allowOutside: o.insecureFileRead);
}

String _defaultPath(String reporter, DateTime at) {
  final t = at.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final stamp =
      '${t.year}${two(t.month)}${two(t.day)}-'
      '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  final ext = switch (reporter) {
    'junit' => 'xml',
    'summary' => 'md',
    _ => reporter,
  };
  return 'apiworkbench-reports${Platform.pathSeparator}'
      'apiworkbench-run-$stamp.$ext';
}

/// Values of the variables marked secret, which the reports mask.
Set<String> _secrets(LoadedRun input) => secretValues([
  input.globals,
  input.collection.variables,
  ?input.environment,
]);

/// Whether anything that would run holds a script.
bool _hasScripts(LoadedRun input) {
  final c = input.collection;
  bool has(String pre, String test) =>
      pre.trim().isNotEmpty || test.trim().isNotEmpty;
  return has(c.preRequestScript, c.testScript) ||
      c.folders.values.any((f) => has(f.preRequestScript, f.testScript)) ||
      input.requests.any((r) => has(r.preRequestScript, r.testScript));
}
