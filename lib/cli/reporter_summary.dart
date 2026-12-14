import '../services/redact.dart';
import 'format.dart';
import 'report.dart';

/// Most failed checks listed; a job summary has a size limit (1 MiB on
/// GitHub), and a long list helps nobody.
const summaryFailureLimit = 50;

/// A Markdown job summary for CI (GitHub's `GITHUB_STEP_SUMMARY`, or any
/// page that renders Markdown): the verdict, the totals, the failed checks
/// with the request they belong to, and the duration.
///
/// Names and messages pass through a [Redactor] built from [secrets], like
/// the other reporters, and are escaped so that a `|`, a line break or HTML
/// in them cannot break the tables.
String renderSummary(RunReport r, {Iterable<String> secrets = const []}) {
  final mask = Redactor(secrets: secrets);
  String cell(String s, [int max = 300]) => _cell(mask.text(s), max: max);

  final b = StringBuffer();
  b.writeln(
    '## ApiWorkbench: ${cell(r.collectionName, 120)} - '
    '${r.passed ? 'passed' : 'failed'}',
  );
  b.writeln();
  final env = r.environmentName;
  b.writeln(
    '${env == null ? '' : 'Environment: ${cell(env, 120)} | '}'
    'Duration: ${formatMs(r.durationMs)} | '
    'Started: ${r.startedAt.toUtc().toIso8601String()}',
  );
  b.writeln();
  b.writeln('| | Total | Failed |');
  b.writeln('|---|---:|---:|');
  b.writeln('| Iterations | ${r.iterationsRun} | ${r.iterationsFailed} |');
  b.writeln('| Requests | ${r.sent.length} | ${r.requestsFailed} |');
  b.writeln('| Assertions | ${r.assertionsTotal} | ${r.assertionsFailed} |');
  b.writeln('| Tests | ${r.testsTotal} | ${r.testsFailed} |');
  if (r.assertionsSkipped > 0) {
    b.writeln();
    b.writeln(
      '${r.assertionsSkipped} assertion'
      '${r.assertionsSkipped == 1 ? ' was' : 's were'} skipped (neither '
      'passed nor failed), such as contract checks without an OpenAPI spec.',
    );
  }
  if (r.hasFlows) {
    b.writeln('| Flow steps | ${r.flowStepsTotal} | ${r.flowStepsFailed} |');
  }

  final rows = <List<String>>[];
  for (final s in r.steps.where((s) => !s.pass)) {
    final where = [if (s.folder.isNotEmpty) s.folder, s.name].join('/');
    for (final f in s.failures) {
      final text = f.detail.isEmpty ? f.message : '${f.message}: ${f.detail}';
      rows.add([
        '${cell('${s.method} $where', 150)}'
            '${r.iterationsPlanned > 1 ? ' (iteration ${s.iteration})' : ''}',
        cell(f.type, 40),
        cell(text),
      ]);
    }
  }
  if (rows.isNotEmpty) {
    b.writeln();
    b.writeln('### Failed checks');
    b.writeln();
    b.writeln('| Request | Type | Message |');
    b.writeln('|---|---|---|');
    for (final row in rows.take(summaryFailureLimit)) {
      b.writeln('| ${row.join(' | ')} |');
    }
    if (rows.length > summaryFailureLimit) {
      b.writeln();
      b.writeln('and ${rows.length - summaryFailureLimit} more.');
    }
  }
  if (r.bailed) {
    b.writeln();
    b.writeln('The run stopped at the first failure (--bail).');
  }
  if (r.warnings.isNotEmpty) {
    b.writeln();
    for (final w in r.warnings) {
      b.writeln('- ${cell(w, 400)}');
    }
  }
  b.writeln();
  return b.toString();
}

/// [s] as one line of a Markdown table cell: line breaks become spaces,
/// `|`, backslashes, backticks and angle brackets are escaped, and a long
/// text is cut at [max] characters.
String _cell(String s, {int max = 300}) {
  var t = s
      .replaceAll(RegExp(r'[\u0000-\u0008\u000B\u000C\u000E-\u001F]'), '')
      .replaceAll(RegExp(r'\s*[\r\n]+\s*'), ' ')
      .trim();
  if (t.length > max) t = '${t.substring(0, max)}...';
  return t
      .replaceAll(r'\', r'\\')
      .replaceAll('|', r'\|')
      .replaceAll('`', r'\`')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}
