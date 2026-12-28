import 'package:args/args.dart';

import '../services/collection_docs.dart'
    show allDocLanguages, defaultDocLanguages;

import 'errors.dart';
import 'version.dart';

export 'errors.dart' show UsageError;

/// Names of the reporters `-r` accepts.
const reporterNames = ['cli', 'json', 'junit', 'html', 'summary'];

/// Output formats of `docs`.
const docsFormats = ['site', 'zip', 'html', 'markdown'];

/// Everything `apiworkbench-cli run` was asked to do.
class RunOptions {
  RunOptions({
    required this.file,
    this.collection,
    this.environment,
    this.globals,
    this.envVars = const {},
    this.globalVars = const {},
    this.iterationData,
    this.iterationCount,
    this.folders = const [],
    this.delayRequestMs = 0,
    this.timeoutRequestMs,
    this.bail = false,
    this.insecure = false,
    this.noScripts = false,
    this.workingDir,
    this.insecureFileRead = false,
    this.openapi,
    this.contract = false,
    this.reporters = const ['cli'],
    this.exports = const {},
    this.color = true,
    this.verbose = false,
  });

  /// Workspace export or Postman file to run.
  final String file;

  /// Name (or id) of the collection to run when [file] holds several.
  final String? collection;

  /// Environment file, or the name of an environment inside [file].
  final String? environment;
  final String? globals;
  final Map<String, String> envVars;
  final Map<String, String> globalVars;
  final String? iterationData;

  /// Null: one iteration per data row, or one without data.
  final int? iterationCount;
  final List<String> folders;
  final int delayRequestMs;
  final int? timeoutRequestMs;
  final bool bail;
  final bool insecure;

  /// Leave out every pre-request and test script (`--no-scripts`). Without
  /// it, a collection with scripts does not run when the script engine is
  /// missing.
  final bool noScripts;

  /// Folder that request body files are read from (null: the current
  /// directory). Relative file paths in the collection start here.
  final String? workingDir;

  /// Let request bodies read files outside [workingDir].
  final bool insecureFileRead;

  /// OpenAPI file that "Matches the OpenAPI spec" checks use, read like a
  /// body file (inside [workingDir]).
  final String? openapi;

  /// Check every response against the spec.
  final bool contract;
  final List<String> reporters;

  /// Reporter name → file path, for the reporters given one.
  final Map<String, String> exports;
  final bool color;
  final bool verbose;
}

/// Everything `apiworkbench-cli docs` was asked to do.
class DocsOptions {
  DocsOptions({
    required this.file,
    this.collection,
    this.environment,
    this.globals,
    this.format = 'site',
    this.output,
    this.languages,
    this.title,
  });

  /// Workspace export, Postman collection, or OpenAPI/Swagger file.
  final String file;
  final String? collection;

  /// Environment file or name: only its variable names are documented.
  final String? environment;

  /// Globals file: read only to find secret values to mask.
  final String? globals;

  /// One of [docsFormats].
  final String format;

  /// Folder (site) or file (zip, html, markdown); null for a default name.
  final String? output;

  /// Code sample generator ids; null for the default six.
  final List<String>? languages;
  final String? title;
}

/// Everything `apiworkbench-cli mock` was asked to do.
class MockOptions {
  MockOptions({
    required this.file,
    this.collection,
    this.environment,
    this.globals,
    this.envVars = const {},
    this.port = 4010,
    this.lan = false,
    this.cors = true,
    this.delayMs = 0,
    this.quiet = false,
  });

  /// Workspace export, Postman collection, or OpenAPI/Swagger file.
  final String file;
  final String? collection;
  final String? environment;
  final String? globals;
  final Map<String, String> envVars;

  /// 0 lets the system choose a free port.
  final int port;

  /// Listen on every network interface instead of this machine only.
  final bool lan;
  final bool cors;
  final int delayMs;

  /// Do not print a line per request.
  final bool quiet;
}

/// What the command line asked for, before any file is read.
sealed class Command {
  const Command();
}

class ShowHelp extends Command {
  const ShowHelp(this.text);
  final String text;
}

class ShowVersion extends Command {
  const ShowVersion();
}

class Run extends Command {
  const Run(this.options);
  final RunOptions options;
}

class Docs extends Command {
  const Docs(this.options);
  final DocsOptions options;
}

class Mock extends Command {
  const Mock(this.options);
  final MockOptions options;
}

ArgParser _runParser() => ArgParser(usageLineLength: 88)
  ..addOption(
    'collection',
    valueHelp: 'name',
    help:
        'Which collection to run when the file has several (name or id).\n'
        'Needed only for a workspace export or Postman dump.',
  )
  ..addSeparator('Variables:')
  ..addOption(
    'environment',
    abbr: 'e',
    valueHelp: 'file',
    help:
        'Environment to use: a Postman environment or ApiWorkbench workspace '
        'file, or the name of an environment inside the input file.',
  )
  ..addOption(
    'globals',
    abbr: 'g',
    valueHelp: 'file',
    help: 'Postman globals file (or a file with one environment).',
  )
  ..addMultiOption(
    'env-var',
    valueHelp: 'key=value',
    help: 'Set an environment variable, over the file\'s. Repeatable.',
  )
  ..addMultiOption(
    'global-var',
    valueHelp: 'key=value',
    help: 'Set a global variable, over the file\'s. Repeatable.',
  )
  ..addOption(
    'iteration-data',
    abbr: 'd',
    valueHelp: 'file',
    help:
        'CSV or JSON data file: one iteration per row, each column a '
        '{{variable}}.',
  )
  ..addSeparator('Run control:')
  ..addOption(
    'iteration-count',
    abbr: 'n',
    valueHelp: 'count',
    help:
        'How many times to run the collection. With a data file the default '
        'is one per row; more than the rows cycles through them.',
  )
  ..addMultiOption(
    'folder',
    valueHelp: 'path',
    help:
        'Run only this folder (and the folders inside it), like "Orders" or '
        '"Orders/Refunds". Repeatable.',
  )
  ..addOption(
    'delay-request',
    valueHelp: 'ms',
    help: 'Wait this long after each request.',
    defaultsTo: '0',
  )
  ..addOption(
    'timeout-request',
    valueHelp: 'ms',
    help:
        'Give up on a request after this long (default: the app\'s limits; '
        'for a WebSocket, SSE or gRPC flow, its own time limit).',
  )
  ..addFlag(
    'bail',
    negatable: false,
    help: 'Stop the run at the first failed request.',
  )
  ..addFlag(
    'insecure',
    negatable: false,
    help: 'Accept self-signed or invalid TLS certificates.',
  )
  ..addFlag(
    'no-scripts',
    negatable: false,
    help:
        'Do not run pre-request and test scripts: their tests are not '
        'checked. Without this, a collection with scripts does not run when '
        'the script engine cannot start.',
  )
  ..addSeparator('Files:')
  ..addOption(
    'working-dir',
    valueHelp: 'path',
    help:
        'Folder that file bodies and form-data files are read from; relative '
        'paths in the collection start here (default: the current folder).',
  )
  ..addFlag(
    'insecure-file-read',
    help:
        'Also let requests read files outside the working directory. Off by '
        'default: a collection can only upload files from inside it.',
  )
  ..addSeparator('OpenAPI contract:')
  ..addOption(
    'openapi',
    valueHelp: 'file',
    help:
        'OpenAPI 3 or Swagger 2 file (JSON or YAML) that "Matches the OpenAPI '
        'spec" tests check responses against. Read from the working '
        'directory, like body files. Default: <file> itself when it is one.',
  )
  ..addFlag(
    'contract',
    negatable: false,
    help:
        'Check every response against the spec (status, content type, '
        'headers and body), as if each request had that test.',
  )
  ..addSeparator('Output:')
  ..addMultiOption(
    'reporters',
    abbr: 'r',
    valueHelp: reporterNames.join(','),
    help: 'Reporters to use, comma separated.',
    defaultsTo: const ['cli'],
    splitCommas: true,
  )
  ..addOption(
    'reporter-json-export',
    valueHelp: 'file',
    help: 'Where the json reporter writes (implies -r json).',
  )
  ..addOption(
    'reporter-junit-export',
    valueHelp: 'file',
    help: 'Where the junit reporter writes (implies -r junit).',
  )
  ..addOption(
    'reporter-html-export',
    valueHelp: 'file',
    help: 'Where the html reporter writes (implies -r html).',
  )
  ..addOption(
    'reporter-summary-export',
    valueHelp: 'file',
    help:
        'Where the summary reporter writes a Markdown job summary (implies '
        '-r summary). Without it the summary is appended to the file named '
        'by \$GITHUB_STEP_SUMMARY.',
  )
  ..addFlag(
    'color',
    defaultsTo: true,
    help: 'Use colors in the cli reporter (when writing to a terminal).',
  )
  ..addFlag(
    'verbose',
    negatable: false,
    help: 'Show response headers and bodies in the cli reporter.',
  )
  ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');

ArgParser _docsParser() => ArgParser(usageLineLength: 88)
  ..addOption(
    'format',
    abbr: 'f',
    valueHelp: docsFormats.join('|'),
    help:
        'site: a folder of linked pages; zip: that site in one .zip; html or '
        'markdown: one document.',
    allowed: docsFormats,
    defaultsTo: 'site',
  )
  ..addOption(
    'output',
    abbr: 'o',
    valueHelp: 'path',
    help:
        'A folder for site, a file for the other formats (default: a name '
        'made from the collection, in the current folder).',
  )
  ..addOption(
    'languages',
    abbr: 'l',
    valueHelp: 'list|all|none',
    help:
        'Code samples to include: generator ids separated by commas, "all" '
        'or "none" (default: ${defaultDocLanguages.join(',')}).',
  )
  ..addOption(
    'title',
    valueHelp: 'text',
    help: 'Title of the documentation (default: the collection name).',
  )
  ..addOption(
    'collection',
    valueHelp: 'name',
    help: 'Which collection to document when the file has several.',
  )
  ..addOption(
    'environment',
    abbr: 'e',
    valueHelp: 'file',
    help:
        'Environment whose variable names are listed (a file, or a name '
        'inside the input). Its values are never written.',
  )
  ..addOption(
    'globals',
    abbr: 'g',
    valueHelp: 'file',
    help: 'Globals file, read only to find secret values to mask.',
  )
  ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');

ArgParser _mockParser() => ArgParser(usageLineLength: 88)
  ..addOption(
    'port',
    abbr: 'p',
    valueHelp: 'number',
    help: 'Port to listen on; 0 picks a free one.',
    defaultsTo: '4010',
  )
  ..addFlag(
    'lan',
    negatable: false,
    help:
        'Listen on every network interface, so other devices can reach the '
        'mock (default: this machine only). In a container this is needed '
        'for a published port.',
  )
  ..addFlag(
    'cors',
    defaultsTo: true,
    help: 'Answer browsers\' cross-origin checks, so web pages can call it.',
  )
  ..addOption(
    'delay',
    valueHelp: 'ms',
    help: 'Wait this long before every answer.',
    defaultsTo: '0',
  )
  ..addOption(
    'collection',
    valueHelp: 'name',
    help: 'Which collection to mock when the file has several (name or id).',
  )
  ..addOption(
    'environment',
    abbr: 'e',
    valueHelp: 'file',
    help:
        'Environment whose variables fill {{placeholders}} in paths and '
        'examples (a file, or a name inside the input).',
  )
  ..addOption(
    'globals',
    abbr: 'g',
    valueHelp: 'file',
    help: 'Postman globals file (or a file with one environment).',
  )
  ..addMultiOption(
    'env-var',
    valueHelp: 'key=value',
    help: 'Set a variable, over the file\'s. Repeatable.',
  )
  ..addFlag(
    'quiet',
    abbr: 'q',
    negatable: false,
    help: 'Do not print a line for each request.',
  )
  ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');

ArgParser _parser() => ArgParser(usageLineLength: 88)
  ..addFlag('version', negatable: false, help: 'Print the version.')
  ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.')
  ..addCommand('run', _runParser())
  ..addCommand('docs', _docsParser())
  ..addCommand('mock', _mockParser());

const _exitCodes = '''
Exit codes:
  0  every request and test passed
  1  a request or test failed
  2  wrong arguments, or a file that cannot be read''';

/// The text of `--help`: the commands, then each command's options.
String usageText() =>
    '''
$cliName $cliVersion
Run, document, mock and report on ApiWorkbench and Postman collections and
OpenAPI files from the command line.

Commands:
  run    Run a collection (or an OpenAPI file's example requests).
  docs   Write documentation for a collection or an OpenAPI file.
  mock   Serve a collection's saved examples (or an OpenAPI file's
         responses) as a local mock server.

Run "$cliName <command> --help" for one command.

${runUsageText()}
${docsUsageText()}
${mockUsageText()}''';

/// The text of `run --help`.
String runUsageText() {
  final run = _runParser();
  return '''
Usage:
  $cliName run <file> [options]
  $cliName --version

<file> is an ApiWorkbench workspace export, a Postman collection,
environment or data export, or an OpenAPI 3 / Swagger 2 file (JSON or YAML).
For an OpenAPI file the requests come from the spec's examples; set
{{baseUrl}} and other variables with --env-var. Its tags are folders for
--folder.

Options of "run":
${run.usage}

Scripts:
  The pre-request and test scripts of the collection you run are run, with
  its script libraries for pm.require(). (The app asks before it first runs
  scripts from an imported collection; here you choose the file yourself.)
  When the script engine cannot start (its native library or script files
  are missing), a collection with scripts is not run and the exit code is 2,
  so tests are never skipped unnoticed. --no-scripts runs it without them.

OpenAPI contract:
  "Matches the OpenAPI spec" tests, and every response with --contract, are
  checked against --openapi (or the file you run, when it is an OpenAPI
  document). Without a spec they are reported as skipped, not passed.

WebSocket, SSE and gRPC requests:
  These run their flow: the steps in the request's Flow tab (send, expect,
  wait, close, expect status), each reported as a check. A request without
  steps passes when it connects. --timeout-request limits the whole flow.
  Only the request's own scripts run for them, not collection or folder
  scripts. Socket.IO and MQTT requests are reported as skipped.

Summary:
  -r summary writes a Markdown job summary (totals, failed checks, duration).
  With no --reporter-summary-export it is appended to the file named by the
  GITHUB_STEP_SUMMARY environment variable, which GitHub Actions shows on the
  run page.

$_exitCodes

Examples:
  $cliName run shop.json -e staging.json -d users.csv
  $cliName run workspace.json --collection "Shop API" --folder Orders --bail
  $cliName run shop.json -r cli,junit --reporter-junit-export results.xml
  $cliName run shop.json -r cli,summary
  $cliName run petstore.yaml --env-var baseUrl=http://localhost:8080
''';
}

/// The text of `docs --help`.
String docsUsageText() {
  final docs = _docsParser();
  return '''
Usage:
  $cliName docs <file> [options]

<file> is an ApiWorkbench workspace export, a Postman collection, or an
OpenAPI 3 / Swagger 2 file (JSON or YAML).

Options of "docs":
${docs.usage}

Secret variables of the environment, globals and collection are masked in
the output, as in the app. Nothing is written outside the --output path.

Exit codes:
  0  the documentation was written
  1  the input could not be read or the output could not be written
  2  wrong arguments

Examples:
  $cliName docs shop.json -o docs/
  $cliName docs petstore.yaml -f zip -o petstore-docs.zip
  $cliName docs shop.json -f markdown --languages curl,python-requests
  $cliName docs shop.json -f html -e staging.json --languages none
''';
}

/// The text of `mock --help`.
String mockUsageText() {
  final mock = _mockParser();
  return '''
Usage:
  $cliName mock <file> [options]

<file> is an ApiWorkbench workspace export, a Postman collection, or an
OpenAPI 3 / Swagger 2 file (JSON or YAML). Every request with a saved
response example becomes a route: its method and the path of its URL, where
:name segments match anything. For an OpenAPI file each operation answers
with the spec's example, or with a sample made from the response schema.
The server runs until it is stopped (Ctrl+C).

Options of "mock":
${mock.usage}

Choosing an answer:
  A route with several examples answers with the one saved from a request
  with the same query parameters, else with its first 2xx example. A request
  can ask for another with a header:
    x-mock-response-code: 404     the example with this status (a status
                                  with no example is answered bare)
    x-mock-response-name: Empty   the example with this name
    x-mock-delay: 800             wait this many milliseconds first

Placeholders in example bodies and headers:
  {{\$path.id}}, {{\$query.page}}, {{\$header.x-trace}}, {{\$body}} and
  {{\$body.user.name}} (a field of a JSON body) come from the request;
  {{variable}} from the environment and collection; {{\$guid}},
  {{\$timestamp}}, {{\$randomInt}} and the other dynamic variables are made
  fresh for each answer.

Exit codes:
  0  the server was stopped
  1  the input could not be read, it has nothing to serve, or the port
     could not be opened
  2  wrong arguments

Examples:
  $cliName mock shop.json
  $cliName mock petstore.yaml --port 8080
  $cliName mock workspace.json --collection "Shop API" -e staging.json
  $cliName mock shop.json --lan --delay 300
''';
}

/// Reads the command line. Throws [UsageError] for anything wrong.
Command parseCommandLine(List<String> args) {
  final ArgResults top;
  try {
    top = _parser().parse(args);
  } on FormatException catch (e) {
    throw UsageError(e.message);
  }
  if (top['help'] == true) return ShowHelp(usageText());
  if (top['version'] == true) return const ShowVersion();
  final cmd = top.command;
  if (cmd == null) {
    if (top.rest.isNotEmpty) {
      throw UsageError('Unknown command "${top.rest.first}".');
    }
    throw UsageError('Missing command. Use: $cliName run <file>');
  }
  if (cmd.name == 'docs') return _parseDocs(cmd);
  if (cmd.name == 'mock') return _parseMock(cmd);
  if (cmd['help'] == true) return ShowHelp(runUsageText());

  if (cmd.rest.isEmpty) {
    throw UsageError('Missing the collection file. Use: $cliName run <file>');
  }
  if (cmd.rest.length > 1) {
    throw UsageError(
      'Expected one file to run, got ${cmd.rest.length}: '
      '${cmd.rest.join(', ')}.',
    );
  }

  final reporters = <String>[];
  for (final r in cmd['reporters'] as List<String>) {
    final name = r.trim().toLowerCase();
    if (name.isEmpty) continue;
    if (!reporterNames.contains(name)) {
      throw UsageError(
        'Unknown reporter "$r". Choose from: ${reporterNames.join(', ')}.',
      );
    }
    if (!reporters.contains(name)) reporters.add(name);
  }
  final exports = <String, String>{};
  for (final name in ['json', 'junit', 'html', 'summary']) {
    final path = cmd['reporter-$name-export'] as String?;
    if (path == null) continue;
    if (path.trim().isEmpty) {
      throw UsageError('--reporter-$name-export needs a file name.');
    }
    exports[name] = path;
    if (!reporters.contains(name)) reporters.add(name);
  }
  if (reporters.isEmpty) reporters.add('cli');

  int? number(String name, {int min = 0}) {
    final raw = cmd[name] as String?;
    if (raw == null) return null;
    final n = int.tryParse(raw.trim());
    if (n == null || n < min) {
      throw UsageError(
        '--$name needs a whole number${min > 0 ? ' of at least $min' : ''}, '
        'got "$raw".',
      );
    }
    return n;
  }

  return Run(
    RunOptions(
      file: cmd.rest.single,
      collection: cmd['collection'] as String?,
      environment: cmd['environment'] as String?,
      globals: cmd['globals'] as String?,
      envVars: _pairs('env-var', cmd['env-var'] as List<String>),
      globalVars: _pairs('global-var', cmd['global-var'] as List<String>),
      iterationData: cmd['iteration-data'] as String?,
      iterationCount: number('iteration-count', min: 1),
      folders: [
        for (final f in cmd['folder'] as List<String>)
          if (f.trim().isNotEmpty) f,
      ],
      delayRequestMs: number('delay-request') ?? 0,
      timeoutRequestMs: number('timeout-request', min: 1),
      bail: cmd['bail'] == true,
      insecure: cmd['insecure'] == true,
      noScripts: cmd['no-scripts'] == true,
      workingDir: _workingDir(cmd['working-dir'] as String?),
      insecureFileRead: cmd['insecure-file-read'] == true,
      openapi: _openapi(cmd['openapi'] as String?),
      contract: cmd['contract'] == true,
      reporters: reporters,
      exports: exports,
      color: cmd['color'] == true,
      verbose: cmd['verbose'] == true,
    ),
  );
}

Command _parseDocs(ArgResults cmd) {
  if (cmd['help'] == true) return ShowHelp(docsUsageText());
  if (cmd.rest.isEmpty) {
    throw UsageError('Missing the file to document. Use: $cliName docs <file>');
  }
  if (cmd.rest.length > 1) {
    throw UsageError(
      'Expected one file to document, got ${cmd.rest.length}: '
      '${cmd.rest.join(', ')}.',
    );
  }
  final output = cmd['output'] as String?;
  if (output != null && output.trim().isEmpty) {
    throw UsageError('--output needs a path.');
  }
  return Docs(
    DocsOptions(
      file: cmd.rest.single,
      collection: cmd['collection'] as String?,
      environment: cmd['environment'] as String?,
      globals: cmd['globals'] as String?,
      format: cmd['format'] as String,
      output: output,
      languages: _languages(cmd['languages'] as String?),
      title: cmd['title'] as String?,
    ),
  );
}

Command _parseMock(ArgResults cmd) {
  if (cmd['help'] == true) return ShowHelp(mockUsageText());
  if (cmd.rest.isEmpty) {
    throw UsageError('Missing the file to mock. Use: $cliName mock <file>');
  }
  if (cmd.rest.length > 1) {
    throw UsageError(
      'Expected one file to mock, got ${cmd.rest.length}: '
      '${cmd.rest.join(', ')}.',
    );
  }
  int number(String name, int max) {
    final raw = cmd[name] as String;
    final n = int.tryParse(raw.trim());
    if (n == null || n < 0 || n > max) {
      throw UsageError(
        '--$name needs a whole number from 0 to $max, got "$raw".',
      );
    }
    return n;
  }

  return Mock(
    MockOptions(
      file: cmd.rest.single,
      collection: cmd['collection'] as String?,
      environment: cmd['environment'] as String?,
      globals: cmd['globals'] as String?,
      envVars: _pairs('env-var', cmd['env-var'] as List<String>),
      port: number('port', 65535),
      lan: cmd['lan'] == true,
      cors: cmd['cors'] == true,
      delayMs: number('delay', 60000),
      quiet: cmd['quiet'] == true,
    ),
  );
}

/// `--languages`: "all", "none", or generator ids separated by commas.
List<String>? _languages(String? raw) {
  if (raw == null) return null;
  final text = raw.trim().toLowerCase();
  if (text == 'all') return allDocLanguages;
  if (text == 'none') return const [];
  final ids = [
    for (final id in raw.split(','))
      if (id.trim().isNotEmpty) id.trim(),
  ];
  if (ids.isEmpty) {
    throw UsageError('--languages needs ids, "all" or "none".');
  }
  final known = allDocLanguages;
  for (final id in ids) {
    if (!known.contains(id)) {
      throw UsageError(
        'Unknown language "$id". Choose from: ${known.join(', ')}, or use '
        '"all" or "none".',
      );
    }
  }
  return ids;
}

String? _openapi(String? path) {
  if (path == null) return null;
  if (path.trim().isEmpty) throw UsageError('--openapi needs a file.');
  return path;
}

String? _workingDir(String? path) {
  if (path == null) return null;
  if (path.trim().isEmpty) throw UsageError('--working-dir needs a folder.');
  return path;
}

Map<String, String> _pairs(String option, List<String> values) {
  final out = <String, String>{};
  for (final v in values) {
    final eq = v.indexOf('=');
    if (eq <= 0) {
      throw UsageError('--$option needs key=value, got "$v".');
    }
    out[v.substring(0, eq).trim()] = v.substring(eq + 1);
  }
  return out;
}
