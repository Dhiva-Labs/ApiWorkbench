import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/net_config.dart' show NetConfigException, createIoClient;
import '../services/openapi_fetch.dart';
import '../services/openapi_sync.dart';
import '../services/redirect_policy.dart' show isWebUrl;
import '../state/app_state.dart';
import '../theme.dart';
import 'adaptive.dart';
import 'help_tip.dart';

/// HTTP clients for fetching OpenAPI documents with the app's proxy and CA
/// certificate settings. Certificates are always verified for this, even
/// when requests are set not to.
HttpClient Function() specHttpClient(AppState state) =>
    () => createIoClient(state.settings.network, verifySsl: true);

/// A picked file's text as an OpenAPI bundle: read from its folder when the
/// picker gave a path, so the files it refers to come along, else from the
/// text alone.
Future<SpecBundle> specBundleForPickedFile(
  String text, {
  String? path,
  required String name,
}) => path == null
    ? openApiBundleFromText(text, fileName: name)
    : loadOpenApiFromFile(path, text: text);

/// The user's words for why a document could not be read.
String specLoadError(Object e) => switch (e) {
  SpecFetchException(:final message) => message,
  NetConfigException(:final message) => message,
  FormatException(:final message) => message,
  _ => 'It could not be read ($e).',
};

/// "Sync from spec": reads the collection's OpenAPI document again (from
/// its URL or a file the user picks), shows what changed, and applies it
/// when asked. A version is saved first, so Version history can undo it.
Future<void> showOpenApiSyncDialog(
  BuildContext context,
  AppState state,
  CollectionModel collection,
) => showDialog<void>(
  context: context,
  builder: (_) => _SyncDialog(state: state, collection: collection),
);

class _SyncDialog extends StatefulWidget {
  const _SyncDialog({required this.state, required this.collection});

  final AppState state;
  final CollectionModel collection;

  @override
  State<_SyncDialog> createState() => _SyncDialogState();
}

class _SyncDialogState extends State<_SyncDialog> {
  late final OpenApiSource? _source = OpenApiSource.of(widget.collection);
  late final _url = TextEditingController(text: _source?.url ?? '');
  bool _busy = false;
  String? _error;
  SpecBundle? _bundle;
  OpenApiSyncPlan? _plan;
  List<String> _notes = const [];

  /// Operations edited here that the user chose to replace anyway.
  final _replace = <String>{};

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  CollectionModel get _c => widget.collection;

  Future<void> _fetch() async {
    final uri = Uri.tryParse(_url.text.trim());
    if (uri == null || !isWebUrl(uri)) {
      setState(() => _error = 'Enter an http:// or https:// address.');
      return;
    }
    await _load(
      () => loadOpenApiFromUrl(uri, newClient: specHttpClient(widget.state)),
    );
  }

  Future<void> _chooseFile() async {
    final List<PlatformFile> picked;
    try {
      picked = await FilePicker.pickFiles(
        dialogTitle: 'Choose the updated OpenAPI document',
        type: FileType.custom,
        allowedExtensions: ['json', 'yaml', 'yml'],
      );
    } catch (e) {
      setState(() => _error = 'The file could not be opened ($e).');
      return;
    }
    if (picked.isEmpty) return;
    final f = picked.first;
    await _load(() async {
      final bytes = await f.readAsBytes();
      return specBundleForPickedFile(
        utf8.decode(bytes, allowMalformed: true),
        path: f.path,
        name: f.name,
      );
    });
  }

  Future<void> _load(Future<SpecBundle> Function() load) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bundle = await load();
      final report = importOpenApiBundle(bundle);
      final fresh = report.collections.single;
      final unsaved = {
        for (final t in widget.state.tabs)
          if (t.dirty && t.sourceCollectionId == _c.id) t.request.id,
      };
      final plan = planOpenApiSync(_c, fresh, editedElsewhere: unsaved);
      if (!mounted) return;
      setState(() {
        _bundle = bundle;
        _plan = plan;
        _notes = report.warnings;
        _replace.clear();
      });
    } catch (e) {
      if (mounted) setState(() => _error = specLoadError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool get _canApply {
    final plan = _plan;
    return !_busy && plan != null && (!plan.isEmpty || _replace.isNotEmpty);
  }

  Future<void> _apply() async {
    final plan = _plan!;
    final bundle = _bundle!;
    final state = widget.state;
    setState(() => _busy = true);
    final OpenApiSyncResult result;
    try {
      result = await applyOpenApiSyncWithHistory(
        state.collectionHistory,
        _c,
        plan,
        replaceEdited: _replace,
        source: OpenApiSource(
          url: bundle.url == null ? '' : sourceUrlToKeep(bundle.url!),
          fileName: bundle.fileName,
          sha256: bundle.sha256,
          importedAt: DateTime.now(),
        ),
      );
    } on OpenApiSyncException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _notes = [e.message, ..._notes];
        });
      }
      return;
    }
    // A copy of the spec, for "Matches the OpenAPI spec" checks.
    unawaited(state.specs.keep(bundle.sha256, bundle.document));
    // Open tabs without unsaved changes show the synced version.
    final touched = {
      for (final i in plan.items)
        if (i.current != null) i.current!.id,
    };
    for (final t in state.tabs) {
      if (t.dirty || t.sourceCollectionId != _c.id) continue;
      if (!touched.contains(t.request.id)) continue;
      final r = _c.requests.where((x) => x.id == t.request.id).firstOrNull;
      if (r != null) t.request = r.clone(sameId: true);
    }
    state.updateCollections();
    if (!mounted) return;
    Navigator.pop(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${_c.name}: ${result.summary}. Version history has the '
          'collection as it was before.',
        ),
      ),
    );
  }

  // ---- layout ------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final plan = _plan;
    return AdaptiveDialog(
      width: 640,
      primary: plan == null
          ? null
          : FilledButton(
              onPressed: _canApply ? _apply : null,
              child: const Text('Apply'),
            ),
      title: Row(
        children: [
          Icon(Icons.sync, color: Palette.accent),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              'Sync ${_c.name} from its spec',
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: plan == null ? _chooser() : _preview(plan),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        if (plan != null)
          TextButton(
            onPressed: _busy
                ? null
                : () => setState(() {
                    _plan = null;
                    _bundle = null;
                  }),
            child: const Text('Back'),
          ),
        if (plan != null)
          FilledButton.icon(
            onPressed: _canApply ? _apply : null,
            icon: const Icon(Icons.check, size: 18),
            label: const Text('Apply'),
          ),
      ],
    );
  }

  String _sourceText() {
    final s = _source;
    if (s == null) return 'This collection was not imported from a spec.';
    final from = s.isUrl
        ? s.url
        : (s.fileName.isNotEmpty ? 'the file ${s.fileName}' : 'pasted text');
    final at = s.importedAt;
    final when = at == null
        ? ''
        : ' on ${at.toLocal().toString().split('.').first}';
    return 'Imported from $from$when.';
  }

  Widget _chooser() => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(
              '${_sourceText()} Read the document again to see what '
              'changed; nothing changes until you apply.',
              style: TextStyle(
                fontSize: 13,
                color: Palette.textDim,
                height: 1.45,
              ),
            ),
          ),
          const HelpTip(
            'New operations are added and changed ones updated. Requests '
            'you edited since the import are kept as they are, and '
            'operations no longer in the document move to the "Removed '
            'from spec" folder: nothing is deleted. A version is saved '
            'first, so Version history can undo the sync.',
            title: 'What sync does',
            example: '2 added, 3 changed, 1 edited here kept',
          ),
        ],
      ),
      const SizedBox(height: 14),
      Row(
        children: [
          Expanded(
            child: TextField(
              controller: _url,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Document URL',
                hintText: 'https://api.example.com/openapi.yaml',
              ),
              onSubmitted: (_) => _fetch(),
            ),
          ),
          const SizedBox(width: 8),
          HelpHover(
            'Downloads the document now, with your proxy and CA certificate '
            'settings, plus the files it refers to on the same site. '
            'ApiWorkbench never fetches it on its own.',
            title: 'Fetch',
            child: FilledButton.tonal(
              onPressed: _busy ? null : _fetch,
              child: const Text('Fetch'),
            ),
          ),
        ],
      ),
      const SizedBox(height: 12),
      HelpHover(
        'Pick the updated .yaml or .json. Files it refers to in its own '
        'folder are read too.',
        title: 'Choose the updated file',
        example: 'openapi.yaml',
        child: OutlinedButton.icon(
          onPressed: _busy ? null : _chooseFile,
          icon: const Icon(Icons.upload_file, size: 18),
          label: const Text('Choose the updated file…'),
        ),
      ),
      if (_busy)
        const Padding(
          padding: EdgeInsets.only(top: 14),
          child: LinearProgressIndicator(),
        ),
      if (_error != null) _note(Icons.error_outline, Palette.danger, _error!),
    ],
  );

  Widget _preview(OpenApiSyncPlan plan) {
    final bundle = _bundle!;
    final from = bundle.url != null
        ? '${bundle.url}'
        : (bundle.fileName.isEmpty ? 'the file' : bundle.fileName);
    final edited = plan.editedLocally;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Palette.surfaceAlt,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Palette.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Read from $from'
                '${bundle.files > 0 ? ' and ${bundle.files} file${bundle.files == 1 ? '' : 's'} it refers to' : ''}',
                style: TextStyle(fontSize: 12, color: Palette.textDim),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 18,
                runSpacing: 8,
                children: [
                  _stat(plan.added.length, 'added'),
                  _stat(plan.updated.length, 'changed'),
                  _stat(plan.removed.length, 'removed'),
                  _stat(edited.length, 'edited here'),
                  _stat(plan.unchanged, 'unchanged'),
                ],
              ),
            ],
          ),
        ),
        if (plan.items.isEmpty)
          _note(
            Icons.done_all,
            Palette.success,
            'Already up to date: the document has no changes for this '
            'collection.',
          ),
        _section(
          'Added',
          'Operations new in the document. They are added to the '
              'collection, in the folder of their tag.',
          plan.added,
          (i) => i.op,
        ),
        _section(
          'Changed',
          'Operations the document changed and you have not edited. They '
              'are updated; their tests, scripts and settings stay.',
          plan.updated,
          _changedFields,
        ),
        if (edited.isNotEmpty) _editedSection(edited),
        _section(
          'No longer in the document',
          'They move to the "$removedFromSpecFolder" folder. Nothing is '
              'deleted; delete them yourself when you no longer need them.',
          plan.removed,
          (_) => 'moves to "$removedFromSpecFolder"',
        ),
        if (plan.keptDeleted.isNotEmpty)
          _note(
            Icons.info_outline,
            Palette.textDim,
            '${plan.keptDeleted.length} '
            '${plan.keptDeleted.length == 1 ? 'operation you deleted stays' : 'operations you deleted stay'} '
            'deleted.',
          ),
        for (final n in _notes) _note(Icons.info_outline, Palette.warning, n),
        if (_busy)
          const Padding(
            padding: EdgeInsets.only(top: 14),
            child: LinearProgressIndicator(),
          ),
      ],
    );
  }

  String _changedFields(OpenApiSyncItem i) {
    final fields = [for (final f in i.changes) f.field];
    if (fields.isEmpty && i.current!.folder != i.incoming!.folder) {
      return 'moves to ${i.incoming!.folder.isEmpty ? 'the top level' : i.incoming!.folder.replaceAll('/', ' › ')}';
    }
    return fields.isEmpty ? i.op : fields.join(', ');
  }

  Widget _stat(int n, String label) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        '$n',
        style: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: Palette.text,
        ),
      ),
      Text(label, style: TextStyle(fontSize: 12, color: Palette.textDim)),
    ],
  );

  static const _shown = 50;

  Widget _heading(String text, String help) => Padding(
    padding: const EdgeInsets.only(top: 16, bottom: 4),
    child: LabelWithHelp(
      text,
      help,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        color: Palette.text,
      ),
    ),
  );

  Widget _section(
    String title,
    String help,
    List<OpenApiSyncItem> items,
    String Function(OpenApiSyncItem) detail,
  ) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _heading('$title (${items.length})', help),
        for (final i in items.take(_shown)) _row(i, detail(i)),
        if (items.length > _shown) _more(items.length - _shown),
      ],
    );
  }

  Widget _editedSection(List<OpenApiSyncItem> items) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _heading(
        'Edited here since the import (${items.length})',
        'The document changed these, but so did you (or they are open with '
            'unsaved changes). They are kept as they are unless you tick '
            'them; ticked ones get the document\'s version, keeping their '
            'tests, scripts and settings.',
      ),
      for (final i in items.take(_shown))
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          dense: true,
          value: _replace.contains(i.op),
          onChanged: _busy
              ? null
              : (v) => setState(() {
                  if (v == true) {
                    _replace.add(i.op);
                  } else {
                    _replace.remove(i.op);
                  }
                }),
          title: _row(i, _changedFields(i), padded: false),
          subtitle: Text(
            _replace.contains(i.op)
                ? 'Replaced with the document\'s version'
                : 'Kept as you edited it',
            style: TextStyle(fontSize: 12, color: Palette.textDim),
          ),
        ),
      if (items.length > _shown) _more(items.length - _shown),
    ],
  );

  Widget _more(int n) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(
      'and $n more',
      style: TextStyle(fontSize: 12, color: Palette.textDim),
    ),
  );

  Widget _row(OpenApiSyncItem i, String detail, {bool padded = true}) {
    final r = (i.incoming ?? i.current)!;
    final webhook = i.op.startsWith('WEBHOOK ');
    return Padding(
      padding: EdgeInsets.only(top: padded ? 4 : 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 58,
            child: Text(
              webhook ? 'HOOK' : r.method,
              style: TextStyle(
                color: webhook ? Palette.textDim : methodColor(r.method),
                fontWeight: FontWeight.w800,
                fontSize: 10.5,
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  r.name,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: Palette.text),
                ),
                Text(
                  detail,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 2,
                  style: TextStyle(fontSize: 11.5, color: Palette.textDim),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _note(IconData icon, Color color, String text) => Padding(
    padding: const EdgeInsets.only(top: 10),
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
