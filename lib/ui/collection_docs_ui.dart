import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/codegen/codegen.dart' show codeGenerators;
import '../services/collection_docs.dart';
import '../services/docs_site.dart';
import '../services/openapi_import.dart';
import '../state/app_state.dart';
import 'app_menu.dart' show savePickedFile;

/// What to produce.
enum DocsOutput { html, markdown, siteFolder, siteZip }

/// The places the export talks to the user's disk. The defaults open the
/// system pickers; tests pass fakes.
class DocsExportIO {
  const DocsExportIO({this.saveFile, this.pickDirectory, this.pickSpec});

  /// Saves [bytes] under a name the user confirms; returns the path, or null
  /// when cancelled.
  final Future<String?> Function(String fileName, List<int> bytes)? saveFile;

  /// Asks for a folder; returns its path, or null when cancelled.
  final Future<String?> Function()? pickDirectory;

  /// Asks for an OpenAPI file; returns its name and text, or null.
  final Future<({String name, String text})?> Function()? pickSpec;

  Future<String?> save(String fileName, List<int> bytes) {
    final f = saveFile;
    if (f != null) return f(fileName, bytes);
    final ext = fileName.contains('.') ? fileName.split('.').last : '';
    return savePickedFile(
      dialogTitle: 'Save collection docs',
      fileName: fileName,
      extensions: [ext],
      bytes: Uint8List.fromList(bytes),
    );
  }

  Future<String?> directory() async {
    final f = pickDirectory;
    if (f != null) return f();
    final uri = await FilePicker.pickDirectory(
      dialogTitle: 'Choose where to put the docs folder',
    );
    // Folder export is offered on desktop, where this is a file URI.
    return uri != null && uri.scheme == 'file' ? uri.toFilePath() : null;
  }

  Future<({String name, String text})?> spec() async {
    final f = pickSpec;
    if (f != null) return f();
    final picked = await FilePicker.pickFiles(
      dialogTitle: 'Choose an OpenAPI or Swagger file',
      type: FileType.custom,
      allowedExtensions: ['json', 'yaml', 'yml'],
    );
    if (picked.isEmpty) return null;
    final bytes = await picked.first.readAsBytes();
    if (bytes.length > _maxSpecBytes) {
      throw const FormatException('That file is larger than 20 MB.');
    }
    return (
      name: picked.first.name,
      text: utf8.decode(bytes, allowMalformed: true),
    );
  }
}

const _maxSpecBytes = 20 * 1024 * 1024;

class _Choice {
  _Choice(this.output, this.languages, this.spec);
  final DocsOutput output;
  final List<String> languages;

  /// The collection made from an OpenAPI file, or null for the open one.
  final _Spec? spec;
}

class _Spec {
  _Spec(this.fileName, this.collection, this.environments);
  final String fileName;
  final CollectionModel collection;
  final List<EnvironmentModel> environments;
}

bool get _desktop => !(Platform.isAndroid || Platform.isIOS);

/// Asks what to make, then saves the documentation of [c] (issue #34, #85):
/// a single HTML page or Markdown file, or a multi-page site as a folder or
/// a .zip, with code samples in the chosen languages. The documentation can
/// also be made from an OpenAPI file instead of [c]; that collection is
/// temporary and is never added to the workspace. Secrets are masked.
Future<void> exportCollectionDocs(
  BuildContext context,
  AppState state,
  CollectionModel c, {
  DocsExportIO io = const DocsExportIO(),
}) async {
  final choice = await showDialog<_Choice>(
    context: context,
    builder: (ctx) => _DocsDialog(c: c, io: io),
  );
  if (choice == null || !context.mounted) return;

  final messenger = ScaffoldMessenger.of(context);
  final source = choice.spec?.collection ?? c;
  final environments = choice.spec?.environments ?? state.environments;
  final secrets = state.secretValues;
  final stem = docFileStem(source.name);
  try {
    final String? where;
    switch (choice.output) {
      case DocsOutput.html:
        final text = await buildCollectionHtmlWithSamples(
          source,
          secrets: secrets,
          languages: choice.languages,
        );
        where = await io.save('$stem-docs.html', utf8.encode(text));
      case DocsOutput.markdown:
        final text = await buildCollectionMarkdownWithSamples(
          source,
          secrets: secrets,
          languages: choice.languages,
        );
        where = await io.save('$stem-docs.md', utf8.encode(text));
      case DocsOutput.siteZip:
        final files = await buildDocsSite(
          source,
          secrets: secrets,
          environments: environments,
          languages: choice.languages,
        );
        where = await io.save(
          '$stem-docs.zip',
          zipDocsSite(files, root: '$stem-docs', modified: DateTime.now()),
        );
      case DocsOutput.siteFolder:
        final parent = await io.directory();
        if (parent == null) return;
        final files = await buildDocsSite(
          source,
          secrets: secrets,
          environments: environments,
          languages: choice.languages,
        );
        final dir = Directory('$parent${Platform.pathSeparator}$stem-docs');
        await writeDocsSite(files, dir);
        where = '${dir.path}${Platform.pathSeparator}index.html';
    }
    if (where == null) return;
    messenger.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 8),
        content: Text(
          'Docs written to $where (tokens and secret variables are masked).',
        ),
      ),
    );
  } on Object catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('Could not save docs: $e')));
  }
}

class _DocsDialog extends StatefulWidget {
  const _DocsDialog({required this.c, required this.io});
  final CollectionModel c;
  final DocsExportIO io;

  @override
  State<_DocsDialog> createState() => _DocsDialogState();
}

class _DocsDialogState extends State<_DocsDialog> {
  var _output = DocsOutput.html;
  final _langs = {...defaultDocLanguages};
  _Spec? _spec;
  var _useSpec = false;
  var _busy = false;
  String? _error;

  Future<void> _pickSpec() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final picked = await widget.io.spec();
      if (picked == null) return;
      final report = importOpenApi(picked.text);
      if (report.collections.isEmpty) {
        throw const FormatException('No requests were found in that file.');
      }
      if (!mounted) return;
      setState(() {
        _spec = _Spec(
          picked.name,
          report.collections.first,
          report.environments,
        );
        _useSpec = true;
      });
    } on FormatException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on FileSystemException {
      if (mounted) setState(() => _error = 'That file could not be read.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall;
    final spec = _useSpec ? _spec : null;
    final outputs = {
      DocsOutput.html: 'HTML page',
      DocsOutput.markdown: 'Markdown',
      if (_desktop) DocsOutput.siteFolder: 'Site (folder)',
      DocsOutput.siteZip: 'Site (.zip)',
    };
    final hint = switch (_output) {
      DocsOutput.html =>
        'One file with its styles built in, light and dark colours, search '
            'and a table of contents. Open it in any browser or attach it to '
            'an email.',
      DocsOutput.markdown =>
        'The same content as plain Markdown, for a README or a wiki.',
      DocsOutput.siteFolder =>
        'A page for every folder and request, a sidebar and search. Put the '
            'folder on any web host or open index.html from disk.',
      DocsOutput.siteZip =>
        'The same site in one .zip, ready to unpack on a web host.',
    };
    return AlertDialog(
      title: const Text('Export collection docs'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Every folder and request with its parameters, headers, body, '
                'auth type, tests, scripts, saved examples and code samples. '
                'Tokens, passwords and secret variables are masked.',
                style: small,
              ),
              const SizedBox(height: 16),
              Text('Documents for', style: theme.textTheme.titleSmall),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  ChoiceChip(
                    label: Text(widget.c.name),
                    selected: !_useSpec,
                    onSelected: (_) => setState(() => _useSpec = false),
                  ),
                  if (_spec != null)
                    ChoiceChip(
                      label: Text(_spec!.fileName),
                      selected: _useSpec,
                      onSelected: (_) => setState(() => _useSpec = true),
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.file_open_outlined, size: 18),
                    label: Text(
                      _spec == null
                          ? 'An OpenAPI file...'
                          : 'Another OpenAPI file...',
                    ),
                    onPressed: _busy ? null : _pickSpec,
                  ),
                ],
              ),
              if (spec != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '${spec.collection.requests.length} requests from '
                    '${spec.fileName}. Nothing is added to your workspace.',
                    style: small,
                  ),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    _error!,
                    style: small?.copyWith(color: theme.colorScheme.error),
                  ),
                ),
              const SizedBox(height: 16),
              Text('Format', style: theme.textTheme.titleSmall),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final e in outputs.entries)
                    ChoiceChip(
                      label: Text(e.value),
                      selected: _output == e.key,
                      onSelected: (_) => setState(() => _output = e.key),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(hint, style: small),
              const SizedBox(height: 16),
              Text('Code samples', style: theme.textTheme.titleSmall),
              Wrap(
                spacing: 4,
                children: [
                  TextButton(
                    onPressed: () => setState(() {
                      _langs
                        ..clear()
                        ..addAll(defaultDocLanguages);
                    }),
                    child: const Text('Default'),
                  ),
                  TextButton(
                    onPressed: () => setState(() {
                      _langs
                        ..clear()
                        ..addAll(allDocLanguages);
                    }),
                    child: const Text('All'),
                  ),
                  TextButton(
                    onPressed: () => setState(_langs.clear),
                    child: const Text('None'),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 2,
                children: [
                  for (final g in codeGenerators)
                    FilterChip(
                      label: Text(g.label),
                      selected: _langs.contains(g.id),
                      visualDensity: VisualDensity.compact,
                      onSelected: (on) => setState(() {
                        on ? _langs.add(g.id) : _langs.remove(g.id);
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '${_langs.length} of ${codeGenerators.length} languages. '
                '{{variables}} stay as placeholders in the samples.',
                style: small,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy || (_useSpec && _spec == null)
              ? null
              : () => Navigator.pop(
                  context,
                  _Choice(_output, [
                    for (final g in codeGenerators)
                      if (_langs.contains(g.id)) g.id,
                  ], _useSpec ? _spec : null),
                ),
          child: const Text('Export'),
        ),
      ],
    );
  }
}

/// A file name stem from a collection name: letters, digits, dashes.
String docFileStem(String name) {
  final stem = name
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  return stem.isEmpty ? 'collection' : stem;
}
