import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/models.dart';
import '../../services/contract_check.dart';
import '../../state/app_state.dart';
import '../../theme.dart';
import '../help_tip.dart';

/// A request's no-code tests: one row per check, a kind and the fields it
/// needs, run after every send and in the collection runner.
class TestsTab extends StatefulWidget {
  const TestsTab({
    super.key,
    required this.request,
    required this.onChanged,
    this.collectionId,
  });

  final RequestModel request;
  final VoidCallback onChanged;

  /// The collection the request is saved in, whose OpenAPI spec
  /// "Matches the OpenAPI spec" uses.
  final String? collectionId;

  @override
  State<TestsTab> createState() => _TestsTabState();
}

class _TestsTabState extends State<TestsTab> {
  RequestModel get req => widget.request;

  void _touch() => widget.onChanged();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        if (req.assertions.isEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 10, left: 4),
            child: Text(
              'Tests run automatically after every send — and in the collection '
              'runner. Example JSON path: data.items[0].id',
              style: TextStyle(color: Palette.textDim, fontSize: 12.5),
            ),
          ),
        for (final a in req.assertions) _row(a),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () {
              setState(() => req.assertions.add(AssertionModel()));
              _touch();
            },
            icon: const Icon(Icons.add, size: 18),
            label: const Text('Add test'),
          ),
        ),
      ],
    );
  }

  Widget _row(AssertionModel a) {
    final enabled = HelpHover(
      'Ticked tests run after every send. Untick to switch this one '
      'off without deleting it.',
      title: a.enabled ? 'Test on' : 'Test off',
      child: Checkbox(
        value: a.enabled,
        onChanged: (v) {
          setState(() => a.enabled = v ?? true);
          _touch();
        },
      ),
    );
    final kind = DropdownButtonFormField<AssertKind>(
      initialValue: a.kind,
      isExpanded: true,
      style: TextStyle(fontSize: 12.5, color: Palette.text),
      items: [
        for (final k in assertKindMenu)
          DropdownMenuItem(
            value: k,
            child: HelpHover(
              kindHelp(k).message,
              title: k.label,
              example: kindHelp(k).example,
              child: Text(k.label, overflow: TextOverflow.ellipsis),
            ),
          ),
      ],
      onChanged: (k) {
        if (k != null) {
          setState(() => a.kind = k);
          _touch();
        }
      },
    );
    final targetHelp = _targetHelp(a.kind);
    final target = TextFormField(
      key: ValueKey('t-${a.hashCode}'),
      initialValue: a.target,
      style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
      decoration: InputDecoration(
        hintText: targetHelp.hint,
        suffixIcon: HelpTip(
          targetHelp.message,
          title: targetHelp.title,
          example: targetHelp.example,
        ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 32,
          minHeight: 32,
        ),
      ),
      onChanged: (v) {
        a.target = v;
        _touch();
      },
    );
    final remove = IconButton(
      tooltip: 'Remove test',
      icon: Icon(Icons.close, size: 16, color: Palette.textDim),
      onPressed: () {
        setState(() => req.assertions.remove(a));
        _touch();
      },
    );
    // A schema gets a box of its own under the row, the spec check a note
    // on where its spec comes from; the other kinds fit on the row.
    final Widget? below = switch (a.kind) {
      AssertKind.jsonSchema => _schemaField(a),
      AssertKind.matchesSpec => _SpecSource(
        key: ValueKey('spec-${widget.collectionId}'),
        collectionId: widget.collectionId,
      ),
      _ => null,
    };
    final inline = a.kind.hasExpected && below == null;
    final expected = a.kind == AssertKind.jsonType
        ? _typeField(a)
        : _expectedField(a);
    // Keyed by the assertion so removing one row never hands its dropdown
    // state to the next.
    return LayoutBuilder(
      key: ObjectKey(a),
      builder: (context, box) {
        if (box.maxWidth >= 600) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              children: [
                Row(
                  children: [
                    enabled,
                    SizedBox(width: 200, child: kind),
                    const SizedBox(width: 8),
                    if (a.kind.hasTarget) ...[
                      Expanded(flex: 2, child: target),
                      const SizedBox(width: 8),
                    ],
                    if (inline)
                      Expanded(flex: 2, child: expected)
                    else if (!a.kind.hasTarget)
                      const Spacer(flex: 2),
                    remove,
                  ],
                ),
                if (below != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(48, 6, 48, 4),
                    child: below,
                  ),
              ],
            ),
          );
        }
        // Narrow: the kind on the first line, its fields below it.
        final indent =
            48 + Theme.of(context).visualDensity.baseSizeAdjustment.dx;
        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.only(bottom: 8),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: Palette.border)),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  enabled,
                  Expanded(child: kind),
                  remove,
                ],
              ),
              if (a.kind.hasTarget)
                Padding(
                  padding: EdgeInsets.fromLTRB(indent, 6, indent, 0),
                  child: target,
                ),
              if (inline)
                Padding(
                  padding: EdgeInsets.fromLTRB(indent, 6, indent, 0),
                  child: expected,
                ),
              if (below != null)
                Padding(
                  padding: EdgeInsets.fromLTRB(indent, 6, 12, 0),
                  child: below,
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _expectedField(AssertionModel a) {
    final help = expectedHelp(a.kind);
    return TextFormField(
      key: ValueKey('x-${a.hashCode}'),
      initialValue: a.expected,
      style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
      decoration: InputDecoration(
        hintText: switch (a.kind) {
          AssertKind.statusEquals => '200',
          AssertKind.timeBelow => '1500',
          AssertKind.headerContains => 'value (empty = just exists)',
          AssertKind.bodyMatches ||
          AssertKind.headerMatches => r'pattern, e.g. ^ok$ or /ok/i',
          AssertKind.arrayLengthEquals ||
          AssertKind.arrayLengthAtLeast ||
          AssertKind.arrayLengthAtMost => 'number of items',
          _ => 'Expected value',
        },
        suffixIcon: HelpTip(
          help.message,
          title: help.title,
          example: help.example,
        ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 32,
          minHeight: 32,
        ),
      ),
      onChanged: (v) {
        a.expected = v;
        _touch();
      },
    );
  }

  Widget _typeField(AssertionModel a) {
    final current = a.expected.trim().toLowerCase();
    final help = expectedHelp(AssertKind.jsonType);
    return DropdownButtonFormField<String>(
      key: ValueKey('x-type-${a.hashCode}'),
      initialValue: jsonTypeNames.contains(current) ? current : null,
      isExpanded: true,
      hint: const Text('Choose a type', style: TextStyle(fontSize: 12.5)),
      style: TextStyle(
        fontSize: 12.5,
        color: Palette.text,
        fontFamily: 'monospace',
      ),
      decoration: InputDecoration(
        suffixIcon: HelpTip(
          help.message,
          title: help.title,
          example: help.example,
        ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 32,
          minHeight: 32,
        ),
      ),
      items: [
        for (final t in jsonTypeNames)
          DropdownMenuItem(value: t, child: Text(t)),
      ],
      onChanged: (t) {
        if (t == null) return;
        a.expected = t;
        _touch();
      },
    );
  }

  Widget _schemaField(AssertionModel a) {
    final help = expectedHelp(AssertKind.jsonSchema);
    final problem = a.expected.trim().isEmpty
        ? null
        : InlineSchema.parse(a.expected).error;
    return TextFormField(
      key: ValueKey('schema-${a.hashCode}'),
      initialValue: a.expected,
      minLines: 3,
      maxLines: 12,
      keyboardType: TextInputType.multiline,
      autocorrect: false,
      enableSuggestions: false,
      style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
      decoration: InputDecoration(
        labelText: 'JSON schema',
        alignLabelWithHint: true,
        hintText: '{"type": "object", "required": ["id"]}',
        errorText: problem,
        errorMaxLines: 3,
        suffixIcon: HelpTip(
          help.message,
          title: help.title,
          example: help.example,
        ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 32,
          minHeight: 32,
        ),
      ),
      onChanged: (v) {
        final before = a.expected.trim().isEmpty
            ? null
            : InlineSchema.parse(a.expected).error;
        a.expected = v;
        final after = v.trim().isEmpty ? null : InlineSchema.parse(v).error;
        if (before != after) setState(() {});
        _touch();
      },
    );
  }

  static ({String title, String message, String example, String hint})
  _targetHelp(AssertKind k) {
    if (k.targetIsHeader) {
      return (
        title: 'Header name',
        message: 'The response header to check. Upper or lower case both work.',
        example: 'Content-Type',
        hint: 'Header name',
      );
    }
    final whole = switch (k) {
      AssertKind.jsonType ||
      AssertKind.arrayLengthEquals ||
      AssertKind.arrayLengthAtLeast ||
      AssertKind.arrayLengthAtMost ||
      AssertKind.jsonSchema => true,
      _ => false,
    };
    return (
      title: 'JSON path',
      message:
          'Where to look in the JSON body: dots for fields and [n] for list '
          'items, counting from 0.'
          '${whole ? ' Leave it empty to check the whole body.' : ''}',
      example: 'data.items[0].id',
      hint: whole ? 'JSON path (empty = body)' : 'JSON path',
    );
  }

  /// What each kind of test does, for the kind menu.
  static ({String message, String example}) kindHelp(
    AssertKind k,
  ) => switch (k) {
    AssertKind.statusEquals => (
      message:
          'Passes when the status code matches. A class like 2xx accepts '
          'any code in that hundred.',
      example: '200  or  2xx',
    ),
    AssertKind.bodyContains => (
      message:
          'Passes when some text appears anywhere in the response body. '
          'Upper and lower case must match.',
      example: '"status":"active"',
    ),
    AssertKind.jsonEquals => (
      message:
          'Passes when the value at a path in the JSON body equals what '
          'you expect.',
      example: 'data.items[0].id = 42',
    ),
    AssertKind.headerContains => (
      message:
          'Passes when a response header contains some text, or only '
          'exists if you leave the value empty.',
      example: 'Content-Type contains json',
    ),
    AssertKind.timeBelow => (
      message:
          'Passes when the response arrives faster than a limit in '
          'milliseconds.',
      example: '500 ms',
    ),
    AssertKind.bodyMatches => (
      message:
          'Passes when a regular expression finds a match in the response '
          'body (its first 1 MB). Write /pattern/i to ignore case.',
      example: r'"id":\s*\d+',
    ),
    AssertKind.jsonExists => (
      message: 'Passes when the JSON body has a value at the path, even null.',
      example: 'data.token',
    ),
    AssertKind.jsonNotExists => (
      message: 'Passes when the JSON body has nothing at the path.',
      example: 'data.password',
    ),
    AssertKind.jsonType => (
      message:
          'Passes when the value at the path is of the type you choose: '
          'string, number, integer, boolean, object, array or null.',
      example: 'data.items is array',
    ),
    AssertKind.arrayLengthEquals => (
      message:
          'Passes when the list at the path has exactly this many items. '
          'Leave the path empty when the body itself is a list.',
      example: 'data.items has 3 items',
    ),
    AssertKind.arrayLengthAtLeast => (
      message: 'Passes when the list at the path has this many items or more.',
      example: 'data.items has at least 1 item',
    ),
    AssertKind.arrayLengthAtMost => (
      message: 'Passes when the list at the path has this many items or fewer.',
      example: 'a page of at most 50 results',
    ),
    AssertKind.headerExists => (
      message: 'Passes when the response has this header, whatever its value.',
      example: 'ETag',
    ),
    AssertKind.headerMatches => (
      message:
          'Passes when a header\'s value matches a regular expression. '
          'Write /pattern/i to ignore case.',
      example: r'Cache-Control matches max-age=\d+',
    ),
    AssertKind.jsonSchema => (
      message:
          'Passes when the JSON body, or the value at a path, matches a '
          'JSON Schema (2020-12) that you paste in. Lists every problem '
          'it finds.',
      example: '{"type": "object", "required": ["id", "name"]}',
    ),
    AssertKind.matchesSpec => (
      message:
          'Passes when the response matches the collection\'s OpenAPI '
          'spec: the status is documented for the operation, and the '
          'content type, headers and body fit it. Skipped when there is '
          'no spec.',
      example: 'GET /pets/{id} → 200 application/json',
    ),
  };

  /// What goes in the expected field of each kind.
  static ({String title, String message, String example}) expectedHelp(
    AssertKind k,
  ) => switch (k) {
    AssertKind.statusEquals => (
      title: 'Expected status',
      message:
          'The status code you expect. A class like 2xx matches any status '
          'from 200 to 299.',
      example: '201  or  2xx',
    ),
    AssertKind.bodyContains => (
      title: 'Text to find',
      message:
          'Passes when this text appears anywhere in the body. Upper and '
          'lower case must match.',
      example: '"ok":true',
    ),
    AssertKind.jsonEquals => (
      title: 'Expected value',
      message:
          'Compared as text with the value at the path. Write strings without '
          'quotes.',
      example: '42  or  true  or  Ada',
    ),
    AssertKind.headerContains => (
      title: 'Expected header text',
      message:
          'Text the header value must contain, ignoring case. Leave empty to '
          'only check that the header is there.',
      example: 'application/json',
    ),
    AssertKind.timeBelow => (
      title: 'Time limit (ms)',
      message:
          'The test fails when the response takes this many milliseconds or '
          'longer.',
      example: '1500  (1.5 seconds)',
    ),
    AssertKind.bodyMatches => (
      title: 'Pattern',
      message:
          'A regular expression, searched for anywhere in the first 1 MB of '
          'the body. /…/i ignores case, /…/s lets . match line breaks, /…/m '
          'makes ^ and \$ match at each line.',
      example: r'"status":\s*"(active|pending)"',
    ),
    AssertKind.headerMatches => (
      title: 'Pattern',
      message:
          'A regular expression the header value must match somewhere in it. '
          'Use ^ and \$ to match the whole value; /…/i ignores case.',
      example: r'^max-age=\d+$',
    ),
    AssertKind.jsonType => (
      title: 'Expected type',
      message:
          'integer is a number without a fraction; number accepts any '
          'number.',
      example: 'array',
    ),
    AssertKind.arrayLengthEquals ||
    AssertKind.arrayLengthAtLeast ||
    AssertKind.arrayLengthAtMost => (
      title: 'Number of items',
      message: 'A whole number: how many items the list should have.',
      example: '3',
    ),
    AssertKind.jsonSchema => (
      title: 'JSON schema',
      message:
          'A JSON Schema (draft 2020-12) as JSON or YAML: type, required, '
          'properties, items, enum, pattern, minimum and the like. A \$ref '
          'to #/\$defs/... points inside this schema.',
      example: '{"type": "array", "items": {"required": ["id"]}}',
    ),
    AssertKind.jsonExists ||
    AssertKind.jsonNotExists ||
    AssertKind.headerExists ||
    AssertKind.matchesSpec => (
      title: 'Nothing to fill in',
      message: 'This test needs no expected value.',
      example: '',
    ),
  };
}

/// Where "Matches the OpenAPI spec" finds its spec, and a way to choose a
/// spec file when the collection has none.
class _SpecSource extends StatefulWidget {
  const _SpecSource({super.key, required this.collectionId});

  final String? collectionId;

  @override
  State<_SpecSource> createState() => _SpecSourceState();
}

class _SpecSourceState extends State<_SpecSource> {
  late Future<(ContractSpec, String?)> _info = _look();

  Future<(ContractSpec, String?)> _look() async {
    final state = context.read<AppState>();
    final id = widget.collectionId;
    final c = state.collectionById(id);
    final spec = await state.specs.forCollection(c);
    final chosen = c == null ? null : await state.specs.chosenFile(c.id);
    return (spec, chosen);
  }

  void _refresh() => setState(() => _info = _look());

  Future<void> _choose() async {
    final id = widget.collectionId;
    if (id == null) return;
    final specs = context.read<AppState>().specs;
    final picked = await FilePicker.pickFile(
      dialogTitle: 'Choose an OpenAPI spec file',
      type: FileType.custom,
      allowedExtensions: ['json', 'yaml', 'yml'],
    );
    final path = picked?.path;
    if (path == null || !mounted) return;
    await specs.chooseFile(id, path);
    if (mounted) _refresh();
  }

  Future<void> _forget() async {
    final id = widget.collectionId;
    if (id == null) return;
    await context.read<AppState>().specs.chooseFile(id, null);
    if (mounted) _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(fontSize: 12, color: Palette.textDim);
    return FutureBuilder<(ContractSpec, String?)>(
      future: _info,
      builder: (context, snap) {
        final info = snap.data;
        if (info == null) {
          return Text('Looking for the spec…', style: style);
        }
        final (spec, chosen) = info;
        final ok = spec.contract != null;
        final canChoose = widget.collectionId != null;
        final usesChosen = ok && spec.chosenFile;
        return Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Icon(
              ok ? Icons.description_outlined : Icons.info_outline,
              size: 15,
              color: ok ? Palette.textDim : Palette.delete,
            ),
            Text(
              ok ? 'Checks against ${spec.source}' : spec.reason!,
              style: style.copyWith(color: ok ? null : Palette.text),
            ),
            if (canChoose && (!ok || usesChosen))
              HelpHover(
                'Pick an OpenAPI 3 or Swagger 2 file (JSON or YAML) on this '
                'device for this collection\'s spec tests. Files it refers '
                'to are read from its folder. The choice stays on this '
                'device and is not exported.',
                title: 'Choose spec file',
                example: 'openapi.yaml',
                child: TextButton.icon(
                  onPressed: _choose,
                  icon: const Icon(Icons.folder_open, size: 16),
                  label: Text(usesChosen ? 'Change…' : 'Choose spec file…'),
                ),
              ),
            if (canChoose && chosen != null)
              TextButton(onPressed: _forget, child: const Text('Forget file')),
          ],
        );
      },
    );
  }
}
