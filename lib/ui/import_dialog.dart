import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../services/import_any.dart';
import '../services/openapi_fetch.dart';
import '../services/openapi_import.dart'
    show decodeJsonOrYaml, looksLikeOpenApi;
import '../services/redirect_policy.dart' show isWebUrl;
import '../state/app_state.dart';
import '../theme.dart';
import 'adaptive.dart';
import 'help_tip.dart';
import 'openapi_sync_dialog.dart'
    show specBundleForPickedFile, specHttpClient, specLoadError;

/// Import Postman collections (v1, v2.0, v2.1), environments, globals and
/// data exports, OpenAPI 3.x and Swagger 2.0 specs (JSON or YAML, from a
/// file, with the files it refers to, or from a URL), HAR captures, or an
/// ApiWorkbench workspace, from files or pasted text.
/// Shows what will be added, and what could not be carried over, before
/// anything changes.
///
/// With [collectionId] the requests are added to that existing collection
/// (under [folder], when given) instead of creating new collections; the
/// user can still change the destination in the dialog.
Future<void> showImportDialog(
  BuildContext context, {
  String? collectionId,
  String folder = '',
}) => showDialog<void>(
  context: context,
  builder: (_) => _ImportDialog(collectionId: collectionId, folder: folder),
);

class _ImportDialog extends StatefulWidget {
  const _ImportDialog({this.collectionId, this.folder = ''});

  final String? collectionId;
  final String folder;

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  final _paste = TextEditingController();
  ImportReport? _report;
  final _sources = <String>[];
  final _errors = <String>[];
  bool _busy = false;

  /// Everything added so far, kept so changing a HAR option can read it
  /// again. OpenAPI documents from a file or URL are kept as read (with the
  /// files they refer to), so reading again never fetches anything.
  final _inputs = <_Input>[];

  /// HAR files: leave out images, fonts, CSS and JS.
  bool _skipStatic = true;

  /// Destination: null creates new collections; otherwise an existing id.
  late String? _target = widget.collectionId;

  /// Folder inside the destination (only while it is the preset one).
  late String _folder = widget.folder;
  bool? _group;

  @override
  void dispose() {
    _paste.dispose();
    super.dispose();
  }

  void _add(String label, String text) {
    final input = _Input(label, text: text);
    _inputs.add(input);
    _read(input);
  }

  void _addBundle(String label, SpecBundle bundle) {
    final input = _Input(label, bundle: bundle);
    _inputs.add(input);
    _read(input);
  }

  void _read(_Input input) {
    final label = input.label;
    try {
      final bundle = input.bundle;
      _report = bundle != null
          ? importOpenApiBundle(bundle, into: _report ?? ImportReport())
          : importAnyFile(
              input.text!,
              into: _report,
              skipStaticAssets: _skipStatic,
            );
      _sources.add(label);
    } on FormatException catch (e) {
      _errors.add('$label: ${e.message}');
    } catch (e) {
      _errors.add('$label: could not be read ($e).');
    }
  }

  /// Reads everything again, after an option that changes the result.
  void _readAgain() {
    _report = null;
    _sources.clear();
    _errors.clear();
    _inputs.forEach(_read);
  }

  /// Mentions an `openapi` or `swagger` key, so it is worth decoding to see.
  static final _maybeSpec = RegExp(r'''["']?(openapi|swagger)["']?\s*:''');

  /// A picked file: an OpenAPI document is read with the files it refers
  /// to (from its folder) and remembered as the collection's source;
  /// anything else is read as before.
  Future<void> _addPicked(String name, String text, String? path) async {
    var spec = false;
    if (_maybeSpec.hasMatch(text)) {
      try {
        spec = looksLikeOpenApi(decodeJsonOrYaml(text));
      } on FormatException {
        spec = false; // the importer reports it below
      }
    }
    if (!spec) return _add(name, text);
    try {
      _addBundle(
        name,
        await specBundleForPickedFile(text, path: path, name: name),
      );
    } catch (e) {
      _errors.add('$name: ${specLoadError(e)}');
    }
  }

  /// Asks for an address and fetches the OpenAPI document there (and the
  /// files on the same site it refers to). Only ever on this explicit
  /// request.
  Future<void> _fromUrl() async {
    final url = await showDialog<Uri>(
      context: context,
      builder: (_) => const _UrlPrompt(),
    );
    if (url == null || !mounted) return;
    final state = context.read<AppState>();
    setState(() => _busy = true);
    try {
      final bundle = await loadOpenApiFromUrl(
        url,
        newClient: specHttpClient(state),
      );
      if (!mounted) return;
      _addBundle('$url', bundle);
    } catch (e) {
      _errors.add('$url: ${specLoadError(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseFiles() async {
    setState(() => _busy = true);
    try {
      final picked = await FilePicker.pickFiles(
        dialogTitle: 'Import API files',
        type: FileType.custom,
        allowedExtensions: ['json', 'yaml', 'yml', 'har'],
      );
      for (final f in picked) {
        final Uint8List bytes;
        try {
          bytes = await f.readAsBytes();
        } on FileSystemException {
          _errors.add('${f.name}: could not be read.');
          continue;
        }
        await _addPicked(
          f.name,
          utf8.decode(bytes, allowMalformed: true),
          f.path,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _addPasted() {
    final text = _paste.text.trim();
    if (text.isEmpty) return;
    setState(() {
      _add('Pasted text', text);
      _paste.clear();
    });
  }

  Future<void> _import() async {
    final r = _report;
    if (r == null || r.isEmpty) return;
    final state = context.read<AppState>();
    // Existing globals keep their values unless the user says otherwise.
    var overwrite = false;
    final clashes = state.conflictingGlobals(r.globals);
    if (clashes.isNotEmpty) {
      final answer = await _askOverwriteGlobals(clashes);
      if (answer == null || !mounted) return;
      overwrite = answer;
    }
    final globals = state.mergeGlobals(r.globals, overwrite: overwrite);
    final target = state.collectionById(_target);
    if (target != null && r.collections.isNotEmpty) {
      final added = state.addToCollection(
        target,
        r.collections,
        folder: _folder,
        groupByCollection: _groupFor(r),
      );
      state.addImported(const [], r.environments);
      if (state.activeEnvironmentId == null && r.environments.length == 1) {
        state.setActiveEnvironment(r.environments.single.id);
      }
      Navigator.pop(context);
      final where = _folder.isEmpty
          ? '"${target.name}"'
          : '"${target.name} › ${_folder.replaceAll('/', ' › ')}"';
      final extras = [
        if (added.variables > 0)
          '${added.variables} new variable${added.variables == 1 ? '' : 's'}',
        if (r.environments.isNotEmpty)
          '${r.environments.length} environment'
              '${r.environments.length == 1 ? '' : 's'}',
        if (globals > 0) '$globals global${globals == 1 ? '' : 's'}',
      ];
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Added ${added.requests} request${added.requests == 1 ? '' : 's'} '
            'to $where${extras.isEmpty ? '' : ' (plus ${extras.join(' and ')})'}',
          ),
        ),
      );
      return;
    }
    final (nc, ne) = state.addImported(r.collections, r.environments);
    // A copy of each spec read, for "Matches the OpenAPI spec" checks.
    for (final i in _inputs) {
      final b = i.bundle;
      if (b != null) unawaited(state.specs.keep(b.sha256, b.document));
    }
    if (state.activeEnvironmentId == null && r.environments.length == 1) {
      state.setActiveEnvironment(r.environments.single.id);
    }
    Navigator.pop(context);
    final parts = [
      if (nc > 0)
        '$nc collection${nc == 1 ? '' : 's'} (${r.requests} requests)',
      if (ne > 0) '$ne environment${ne == 1 ? '' : 's'}',
      if (globals > 0) '$globals global${globals == 1 ? '' : 's'}',
    ];
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Imported ${parts.join(' and ')}')));
  }

  /// Asks whether imported globals replace the existing ones named
  /// [names]: true replaces, false keeps them, null cancels the import.
  Future<bool?> _askOverwriteGlobals(List<String> names) {
    const shown = 8;
    final list = names.take(shown).join(', ');
    final more = names.length > shown
        ? ' and ${names.length - shown} more'
        : '';
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(
          names.length == 1
              ? 'Replace the global "${names.single}"?'
              : 'Replace ${names.length} globals?',
        ),
        content: SizedBox(
          width: 420,
          child: Text(
            'The import has other values for '
            '${names.length == 1 ? 'a global you already have' : 'globals you already have'}'
            ': $list$more. Keep your values, or replace them with the '
            'imported ones? New globals are added either way.',
            style: const TextStyle(height: 1.45),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep mine'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Replace'),
          ),
        ],
      ),
    );
  }

  /// Several imported collections default to one folder each, so their
  /// requests don't mix in the destination.
  bool _groupFor(ImportReport r) => _group ?? r.collections.length > 1;

  Widget _destination(ImportReport r) {
    final state = context.watch<AppState>();
    if (state.collections.isEmpty) return const SizedBox.shrink();
    final target = state.collectionById(_target);
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: _targetDropdown(r, state, target)),
              const HelpTip(
                'A new collection keeps the import separate. An existing one '
                'gets the requests added; its own requests and variable values '
                'are not changed.',
                title: 'Import into',
                example: 'Existing: Shop API',
              ),
            ],
          ),
          if (target != null && _folder.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: HelpHover(
                'Requests go inside this folder of the collection. Remove the '
                'chip to import at the top level instead.',
                title: 'Destination folder',
                example: 'Shop API › Orders',
                child: InputChip(
                  avatar: Icon(
                    Icons.folder_outlined,
                    size: 16,
                    color: Palette.textDim,
                  ),
                  label: Text(
                    'In folder ${_folder.replaceAll('/', ' › ')}',
                    style: const TextStyle(fontSize: 12.5),
                  ),
                  onDeleted: () => setState(() => _folder = ''),
                  deleteButtonTooltipMessage: 'Import at the collection root',
                ),
              ),
            ),
          if (target != null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              dense: true,
              value: _groupFor(r),
              onChanged: (v) => setState(() => _group = v),
              title: Row(
                children: [
                  Flexible(
                    child: Text(
                      r.collections.length == 1
                          ? 'Put the requests in a folder named '
                                '"${r.collections.single.name}"'
                          : 'Put each imported collection in its own folder',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                  const HelpTip(
                    'Keeps imported requests together in their own folder, '
                    'so they do not mix with requests already in the '
                    'collection.',
                    title: 'Group in a folder',
                    example: 'Shop API › Petstore › Get pet',
                  ),
                ],
              ),
              subtitle: Text(
                'Existing requests and variable values are left as they are.',
                style: TextStyle(fontSize: 12, color: Palette.textDim),
              ),
            ),
        ],
      ),
    );
  }

  Widget _targetDropdown(
    ImportReport r,
    AppState state,
    CollectionModel? target,
  ) => DropdownButtonFormField<String>(
    initialValue: target?.id ?? '',
    isExpanded: true,
    decoration: const InputDecoration(labelText: 'Import into'),
    items: [
      DropdownMenuItem(
        value: '',
        child: Text(
          r.collections.length > 1 ? 'New collections' : 'A new collection',
        ),
      ),
      for (final c in state.collections)
        DropdownMenuItem(
          value: c.id,
          child: Text('Existing: ${c.name}', overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: (v) => setState(() {
      _target = (v == null || v.isEmpty) ? null : v;
      if (_target != widget.collectionId) _folder = '';
    }),
  );

  @override
  Widget build(BuildContext context) {
    final r = _report;
    final ready = r != null && !r.isEmpty;
    final preset = context.read<AppState>().collectionById(widget.collectionId);
    return AdaptiveDialog(
      width: 640,
      primary: FilledButton(
        onPressed: ready ? _import : null,
        child: const Text('Import'),
      ),
      title: Row(
        children: [
          Icon(Icons.download_outlined, color: Palette.accent),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              preset == null ? 'Import' : 'Import into ${preset.name}',
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    'OpenAPI 3.x and Swagger 2.0 specs (JSON or YAML, from a '
                    'file or a URL), HAR captures from browser dev tools, '
                    'Postman collections '
                    '(v1, v2.0, v2.1), single requests or folders, '
                    'environments, globals and full data exports, or an '
                    'ApiWorkbench workspace. Add as many as you like, then '
                    'choose where they go.',
                    style: TextStyle(
                      fontSize: 13,
                      color: Palette.textDim,
                      height: 1.45,
                    ),
                  ),
                ),
                const HelpTip(
                  'Postman: open the … menu on a collection or environment '
                  'and choose Export. OpenAPI and Swagger: use the .json or '
                  '.yaml file of your API (files it refers to in its folder '
                  'are read too), or its URL. HAR: in the browser dev tools '
                  'Network tab, right-click and choose "Save all as HAR". '
                  'Nothing changes here until you press Import.',
                  title: 'Getting files to import',
                  example:
                      'openapi.yaml, shop.har, Shop API.postman_collection.json',
                ),
              ],
            ),
            const SizedBox(height: 14),
            _dropZone(),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: HelpHover(
                'Fetch an OpenAPI or Swagger document from its address, '
                'with your proxy and CA certificate settings. Files it '
                'refers to on the same site are fetched too. "Sync from '
                'spec" on the collection can fetch it again later.',
                title: 'Import from a URL',
                example: 'https://petstore3.swagger.io/api/v3/openapi.json',
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _fromUrl,
                  icon: const Icon(Icons.link, size: 18),
                  label: const Text('OpenAPI from a URL…'),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _paste,
              minLines: 3,
              maxLines: 6,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              decoration: InputDecoration(
                hintText: 'Or paste JSON or YAML here',
                suffixIcon: Padding(
                  padding: const EdgeInsets.all(6),
                  child: HelpHover(
                    'Add the pasted text to the list to import. It can be '
                    'JSON or YAML; you can paste several, one after another.',
                    title: 'Add pasted text',
                    example:
                        'openapi: 3.0.3, or {"info": {"name": "Shop API"}, …}',
                    child: TextButton(
                      onPressed: _addPasted,
                      child: const Text('Add'),
                    ),
                  ),
                ),
              ),
            ),
            _harOption(),
            if (_errors.isNotEmpty) ...[
              const SizedBox(height: 12),
              for (final e in _errors)
                _note(Icons.error_outline, Palette.danger, e),
            ],
            if (r != null && !r.isEmpty) ...[
              const SizedBox(height: 16),
              _summary(r),
              if (r.collections.isNotEmpty) _destination(r),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: ready ? _import : null,
          icon: const Icon(Icons.check, size: 18),
          label: const Text('Import'),
        ),
      ],
    );
  }

  /// Applies to HAR files only; changing it reads the added files again.
  Widget _harOption() => CheckboxListTile(
    contentPadding: EdgeInsets.zero,
    controlAffinity: ListTileControlAffinity.leading,
    dense: true,
    value: _skipStatic,
    onChanged: (v) => setState(() {
      _skipStatic = v ?? true;
      _readAgain();
    }),
    title: Row(
      children: [
        const Flexible(
          child: Text(
            'Skip static assets (images, fonts, CSS, JS)',
            style: TextStyle(fontSize: 13),
          ),
        ),
        const HelpTip(
          'HAR captures list every file the page loaded. With this on, '
          'images, fonts, stylesheets, scripts and media are left out so '
          'only the API calls are imported. It only affects HAR files.',
          title: 'Skip static assets',
          example: 'logo.png, app.js, site.css, font.woff2',
        ),
      ],
    ),
    subtitle: Text(
      'Applies to HAR files from browser dev tools.',
      style: TextStyle(fontSize: 12, color: Palette.textDim),
    ),
  );

  Widget _dropZone() => HelpHover(
    'Pick one or more files: OpenAPI or Swagger specs (.json, .yaml, .yml), '
    'HAR captures (.har), or Postman and ApiWorkbench exports (.json). Each '
    'one is checked and added to the summary below.',
    title: 'Choose files',
    example: 'openapi.yaml, shop.har, Shop API.postman_collection.json',
    child: _dropZoneBox(),
  );

  Widget _dropZoneBox() => InkWell(
    borderRadius: BorderRadius.circular(10),
    onTap: _busy ? null : _chooseFiles,
    child: Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 22),
      decoration: BoxDecoration(
        color: Palette.accentSoft.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Palette.accent.withValues(alpha: 0.5)),
      ),
      child: Column(
        children: [
          _busy
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                )
              : Icon(Icons.upload_file, size: 28, color: Palette.accent),
          const SizedBox(height: 8),
          Text(
            'Choose files',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: Palette.text,
              fontSize: 13.5,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            _sources.isEmpty
                ? '.json, .yaml, .yml or .har: OpenAPI, Swagger, HAR, '
                      'Postman or ApiWorkbench'
                : 'Added: ${_sources.join(', ')}',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: Palette.textDim),
          ),
        ],
      ),
    ),
  );

  Widget _summary(ImportReport r) {
    Widget stat(String n, String label, String help) => Expanded(
      child: HelpHover(
        help,
        title: '$n $label',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              n,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: Palette.text,
              ),
            ),
            Text(label, style: TextStyle(fontSize: 12, color: Palette.textDim)),
          ],
        ),
      ),
    );
    final converted = r.assertionsFromScripts + r.capturesFromScripts;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Palette.surfaceAlt,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Palette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LabelWithHelp(
            'Ready to import · ${r.formats.join(', ')}',
            'What was found in the files and pasted text so far. Nothing is '
                'saved until you press Import.',
            example: 'OpenAPI 3.0, Postman collection v2.1',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: Palette.text,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              stat(
                '${r.collections.length}',
                _noun(r.collections.length, 'collection'),
                'Collections found in what you added. Each becomes a '
                    'collection, or a folder in the one you pick below.',
              ),
              stat(
                '${r.folders}',
                _noun(r.folders, 'folder'),
                'Folders inside those collections. They are kept as folders '
                    'here.',
              ),
              stat(
                '${r.requests}',
                _noun(r.requests, 'request'),
                'Requests that will be added, with their params, headers, '
                    'body and auth.',
              ),
              stat(
                '${r.environments.length}',
                _noun(r.environments.length, 'environment'),
                'Environments and globals, added to the Environments list. '
                    'A single one becomes active if none is.',
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final c in r.collections)
            _line(
              Icons.inventory_2_outlined,
              '${c.name} — ${c.requests.length} '
              '${_noun(c.requests.length, 'request')}'
              '${c.variables.isEmpty ? '' : ', ${c.variables.length} ${_noun(c.variables.length, 'variable')}'}',
            ),
          for (final e in r.environments)
            _line(
              Icons.public,
              '${e.name} — ${e.variables.length} '
              '${_noun(e.variables.length, 'variable')}',
            ),
          if (converted > 0)
            _note(
              Icons.auto_fix_high,
              Palette.success,
              'Converted from scripts: ${r.assertionsFromScripts} tests and '
              '${r.capturesFromScripts} captured values.',
            ),
          if (r.scriptsNote case final scripts?)
            _note(Icons.code, Palette.textDim, scripts),
          for (final w in r.warnings)
            _note(Icons.info_outline, Palette.warning, w),
        ],
      ),
    );
  }

  Widget _line(IconData icon, String text) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Row(
      children: [
        Icon(icon, size: 15, color: Palette.textDim),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, color: Palette.text),
          ),
        ),
      ],
    ),
  );

  Widget _note(IconData icon, Color color, String text) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 12.5, color: Palette.text, height: 1.4),
          ),
        ),
      ],
    ),
  );
}

String _noun(int n, String word) => n == 1 ? word : '${word}s';

/// One thing added to the import: text, or an OpenAPI document read from a
/// file or URL with the files it refers to.
class _Input {
  _Input(this.label, {this.text, this.bundle});

  final String label;
  final String? text;
  final SpecBundle? bundle;
}

/// Asks for the address of an OpenAPI document.
class _UrlPrompt extends StatefulWidget {
  const _UrlPrompt();

  @override
  State<_UrlPrompt> createState() => _UrlPromptState();
}

class _UrlPromptState extends State<_UrlPrompt> {
  final _url = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  void _submit() {
    final uri = Uri.tryParse(_url.text.trim());
    if (uri == null || !isWebUrl(uri)) {
      setState(() => _error = 'Enter an http:// or https:// address.');
      return;
    }
    if (uri.userInfo.isNotEmpty) {
      setState(
        () => _error = 'Leave the user name and password out of the address.',
      );
      return;
    }
    Navigator.pop(context, uri);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('OpenAPI from a URL'),
    content: SizedBox(
      width: 460,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _url,
            autofocus: true,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              labelText: 'Document URL',
              hintText: 'https://api.example.com/openapi.yaml',
              errorText: _error,
            ),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 10),
          Text(
            'Fetched once, now. Files it refers to on the same site are '
            'fetched too; up to 20 MB, 30 seconds.',
            style: TextStyle(fontSize: 12, color: Palette.textDim),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Fetch')),
    ],
  );
}
