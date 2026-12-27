import 'dart:io';

import 'package:path/path.dart' as p;

import '../../services/collection_docs.dart';
import '../../services/docs_site.dart';
import '../errors.dart';
import '../loader.dart';
import '../options.dart';
import '../version.dart';

/// `apiworkbench-cli docs`: writes documentation for a collection or an
/// OpenAPI file. Returns the exit code: 0 written, 1 when the input cannot
/// be read or the output cannot be written. (Wrong arguments never get here:
/// they are a [UsageError], exit code 2.)
Future<int> runDocs(
  DocsOptions o, {
  required StringSink out,
  required StringSink err,
}) async {
  try {
    final loaded = await loadDocs(o);
    for (final n in loaded.specNotes) {
      err.writeln('$cliName: ${o.file}: $n');
    }
    final c = loaded.collection;
    final stem = docsStem(c.name);
    final languages = o.languages;

    switch (o.format) {
      case 'site' || 'zip':
        final files = await buildDocsSite(
          c,
          secrets: loaded.secrets,
          environments: loaded.environments,
          languages: languages,
        );
        if (o.format == 'site') {
          final dir = Directory(o.output ?? '$stem-docs');
          if (File(dir.path).existsSync()) {
            throw InputError(
              '${dir.path} is a file; --output must be a folder.',
            );
          }
          final n = await writeDocsSite(files, dir);
          out.writeln('Wrote $n files to ${dir.path}${Platform.pathSeparator}');
        } else {
          final file = _outputFile(o.output, '$stem-docs.zip');
          final bytes = zipDocsSite(files, root: '$stem-docs');
          file.parent.createSync(recursive: true);
          file.writeAsBytesSync(bytes);
          out.writeln('Wrote ${file.path}');
        }
      case 'html':
        final text = await buildCollectionHtmlWithSamples(
          c,
          secrets: loaded.secrets,
          languages: languages,
        );
        _writeText(_outputFile(o.output, '$stem.html'), text, out);
      default:
        final text = await buildCollectionMarkdownWithSamples(
          c,
          secrets: loaded.secrets,
          languages: languages,
        );
        _writeText(_outputFile(o.output, '$stem.md'), text, out);
    }
    return 0;
  } on InputError catch (e) {
    err.writeln('$cliName: ${e.message}');
    return 1;
  } on FileSystemException catch (e) {
    err.writeln(
      '$cliName: Cannot write ${e.path ?? 'the output'}: '
      '${e.osError?.message ?? e.message}.',
    );
    return 1;
  } on ArgumentError catch (e) {
    // writeDocsSite refuses a path that would leave the output folder.
    err.writeln('$cliName: Refusing to write ${e.invalidValue}: ${e.message}.');
    return 1;
  }
}

/// [path] as the output file; a folder gets [fallback] inside it.
File _outputFile(String? path, String fallback) {
  if (path == null) return File(fallback);
  if (Directory(path).existsSync()) return File(p.join(path, fallback));
  return File(path);
}

void _writeText(File file, String text, StringSink out) {
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(text);
  out.writeln('Wrote ${file.path}');
}
