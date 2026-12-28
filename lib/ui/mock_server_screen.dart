import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../services/mock/mock_server.dart';
import '../services/mock/mock_table.dart';
import '../state/app_state.dart';
import '../state/mock_controller.dart';
import '../theme.dart';
import 'adaptive.dart';
import 'help_tip.dart';

/// Opens the mock server page, on [collectionId] when given, else on the
/// collection being served, else on the first one.
void showMockServer(BuildContext context, {String? collectionId}) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MockServerScreen(collectionId: collectionId),
    ),
  );
}

/// Start and stop the mock server, see its routes and the requests it
/// answered. The server belongs to the app, not to this page: it keeps
/// running when the page is closed.
class MockServerScreen extends StatefulWidget {
  const MockServerScreen({super.key, this.collectionId});

  final String? collectionId;

  @override
  State<MockServerScreen> createState() => _MockServerScreenState();
}

class _MockServerScreenState extends State<MockServerScreen> {
  late final AppState _state = context.read<AppState>();
  late final MockController _mock = _state.mock;
  late final TextEditingController _port;
  late final TextEditingController _delay;
  late bool _lan;
  late bool _cors;
  String? _collectionId;
  bool _showLog = false;

  @override
  void initState() {
    super.initState();
    final s = _state.settings.mock;
    _port = TextEditingController(text: '${s.port}');
    _delay = TextEditingController(text: '${s.delayMs}');
    _lan = s.lan;
    _cors = s.cors;
    _collectionId =
        _mock.collectionId ??
        widget.collectionId ??
        _state.collections.firstOrNull?.id;
  }

  @override
  void dispose() {
    _port.dispose();
    _delay.dispose();
    super.dispose();
  }

  CollectionModel? get _collection {
    final id = _mock.collectionId ?? _collectionId;
    return id == null ? null : _state.collectionById(id);
  }

  Future<void> _start() async {
    final c = _collection;
    if (c == null) return;
    final port = int.tryParse(_port.text.trim());
    if (port == null || port < 0 || port > 65535) {
      _toast('The port is a number from 0 to 65535 (0 picks a free one).');
      return;
    }
    final delay = (int.tryParse(_delay.text.trim()) ?? 0).clamp(0, 60000);
    final settings = MockSettings(
      port: port,
      lan: _lan,
      cors: _cors,
      delayMs: delay,
    );
    // Remember the choices for next time.
    final all = _state.settings;
    final old = all.mock;
    if (old.port != port ||
        old.lan != _lan ||
        old.cors != _cors ||
        old.delayMs != delay) {
      all.mock = settings;
      _state.updateSettings(all);
    }
    _delay.text = '$delay';
    await _mock.start(c, settings);
  }

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    _toast('Copied $text');
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    // Collections and their examples can change while the page is open.
    context.watch<AppState>();
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Mock server',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
      ),
      body: ListenableBuilder(
        listenable: _mock,
        builder: (context, _) {
          final c = _collection;
          if (_state.collections.isEmpty) return const _NoCollections();
          final table = c == null ? MockTable.empty() : _mock.tableFor(c);
          final wide = MediaQuery.sizeOf(context).width >= 900;
          return CustomScrollView(
            slivers: [
              SliverToBoxAdapter(child: _controls(c, table)),
              SliverToBoxAdapter(
                child: Divider(height: 1, color: Palette.border),
              ),
              if (wide)
                SliverFillRemaining(
                  hasScrollBody: true,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: CustomScrollView(slivers: _routeSlivers(table)),
                      ),
                      VerticalDivider(width: 1, color: Palette.border),
                      Expanded(child: _LogPane(mock: _mock, slivers: false)),
                    ],
                  ),
                )
              else ...[
                SliverToBoxAdapter(child: _paneSwitch(table)),
                if (_showLog)
                  _LogPane(mock: _mock, slivers: true)
                else
                  ..._routeSlivers(table),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _controls(CollectionModel? c, MockTable table) {
    final running = _mock.running;
    final busy = _mock.busy;
    final locked = running || busy;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 320),
                child: HelpHover(
                  'The collection whose saved response examples are served. '
                  'Each request with an example becomes a route.',
                  title: 'Collection',
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('mock-collection-${c?.id}'),
                    initialValue: c?.id,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: 'Collection',
                      labelStyle: TextStyle(
                        fontSize: 12,
                        color: Palette.textDim,
                      ),
                    ),
                    style: TextStyle(fontSize: 13, color: Palette.text),
                    items: [
                      for (final x in _state.collections)
                        DropdownMenuItem(
                          value: x.id,
                          child: Text(x.name, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: locked
                        ? null
                        : (v) => setState(() => _collectionId = v),
                  ),
                ),
              ),
              _numField(
                'Port',
                _port,
                enabled: !locked,
                help:
                    'The port the mock listens on, from 1024 to 65535. 0 '
                    'picks a free one.',
                example: '4010',
              ),
              _numField(
                'Delay (ms)',
                _delay,
                enabled: !locked,
                help:
                    'Wait this long before every answer, to see how your '
                    'app behaves on a slow connection. One request can ask '
                    'for its own with an x-mock-delay header.',
                example: '800',
              ),
              _switch(
                'Other devices',
                _lan,
                locked ? null : (v) => setState(() => _lan = v),
                title: 'Reachable from other devices',
                help:
                    'Off: only programs on this device can call the mock. '
                    'On: phones and computers on the same network can too, '
                    'at this device\'s network address. Anyone on that '
                    'network can then read the examples.',
              ),
              _switch(
                'Web pages (CORS)',
                _cors,
                locked ? null : (v) => setState(() => _cors = v),
                title: 'Allow web pages to call it',
                help:
                    'Answers browsers\' cross-origin checks, so a web app '
                    'running on another address can call the mock.',
              ),
              if (running)
                OutlinedButton.icon(
                  onPressed: busy ? null : _mock.stop,
                  icon: const Icon(Icons.stop, size: 18),
                  label: const Text('Stop'),
                )
              else
                FilledButton.icon(
                  onPressed: busy || c == null || table.routes.isEmpty
                      ? null
                      : _start,
                  icon: const Icon(Icons.play_arrow, size: 18),
                  label: const Text('Start'),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_mock.error != null)
            Text(
              _mock.error!,
              style: TextStyle(color: Palette.danger, fontSize: 12.5),
            )
          else if (running)
            _runningLine()
          else
            Text(
              table.routes.isEmpty
                  ? 'Nothing to serve yet: no request in this collection '
                        'has a saved example.'
                  : 'Stopped. Start it, then send requests to its address '
                        'instead of the real server.',
              style: TextStyle(color: Palette.textDim, fontSize: 12.5),
            ),
        ],
      ),
    );
  }

  Widget _runningLine() {
    final urls = [_mock.localUrl, ..._mock.lanUrls];
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Icon(Icons.circle, size: 10, color: Palette.success),
        Text(
          'Running on',
          style: TextStyle(color: Palette.textDim, fontSize: 12.5),
        ),
        for (final u in urls)
          HelpHover(
            'Copy this address. Set your {{baseUrl}} variable to it (or '
            'your app\'s API address) and requests are answered here.',
            title: 'Mock address',
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => _copy(u),
              child: Container(
                // A finger needs the full touch height; a mouse does not.
                constraints: BoxConstraints(
                  minHeight: isTouch(context) ? minTouchTarget : 0,
                ),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      u,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 13,
                        color: Palette.accent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(Icons.copy, size: 14, color: Palette.textDim),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _paneSwitch(MockTable table) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
    child: Align(
      alignment: Alignment.centerLeft,
      child: SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: [
          ButtonSegment(
            value: false,
            label: Text('Routes (${table.routes.length})'),
          ),
          const ButtonSegment(value: true, label: Text('Requests')),
        ],
        selected: {_showLog},
        onSelectionChanged: (v) => setState(() => _showLog = v.first),
      ),
    ),
  );

  List<Widget> _routeSlivers(MockTable table) {
    if (table.routes.isEmpty) {
      return [
        SliverToBoxAdapter(child: _HowToAddExamples(skipped: table.skipped)),
      ];
    }
    final base = _mock.running ? _mock.localUrl : '';
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
          child: Text(
            '${table.routes.length} '
            '${table.routes.length == 1 ? 'route' : 'routes'}, '
            '${table.replyCount} '
            '${table.replyCount == 1 ? 'example' : 'examples'}',
            style: TextStyle(
              color: Palette.textDim,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
      SliverList.builder(
        itemCount: table.routes.length,
        itemBuilder: (context, i) => _RouteRow(
          route: table.routes[i],
          onCopy: () => _copy('$base${table.routes[i].pattern}'),
        ),
      ),
      if (table.skipped.isNotEmpty)
        SliverToBoxAdapter(child: _SkippedNote(skipped: table.skipped)),
      const SliverToBoxAdapter(child: _ChoosingHelp()),
    ];
  }

  Widget _numField(
    String label,
    TextEditingController ctrl, {
    required bool enabled,
    required String help,
    String? example,
  }) => SizedBox(
    width: 130,
    child: TextField(
      controller: ctrl,
      enabled: enabled,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      style: const TextStyle(fontSize: 13),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: TextStyle(fontSize: 12, color: Palette.textDim),
        suffixIcon: HelpTip(help, title: label, example: example),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 32,
          minHeight: 32,
        ),
      ),
    ),
  );

  Widget _switch(
    String label,
    bool value,
    ValueChanged<bool>? onChanged, {
    required String title,
    required String help,
  }) => HelpHover(
    help,
    title: title,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Switch(value: value, onChanged: onChanged),
        const SizedBox(width: 2),
        Text(label, style: const TextStyle(fontSize: 13)),
      ],
    ),
  );
}

class _RouteRow extends StatelessWidget {
  const _RouteRow({required this.route, required this.onCopy});

  final MockRoute route;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final replies = route.replies;
    final shown = replies.take(4).map((r) => '${r.status} ${r.name}');
    final more = replies.length - 4;
    return InkWell(
      onTap: onCopy,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: 14,
          vertical: isTouch(context) ? 10 : 7,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 58,
              child: Text(
                route.method,
                style: TextStyle(
                  color: methodColor(route.method),
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    route.pattern,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 13,
                      color: Palette.text,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${shown.join('  ·  ')}${more > 0 ? '  ·  +$more more' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Palette.textDim, fontSize: 11.5),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 8, top: 2),
              child: Icon(Icons.copy, size: 14, color: Palette.textDim),
            ),
          ],
        ),
      ),
    );
  }
}

class _SkippedNote extends StatelessWidget {
  const _SkippedNote({required this.skipped});
  final List<MockSkipped> skipped;

  @override
  Widget build(BuildContext context) {
    final names = skipped.take(12).map((s) => s.requestName).join(', ');
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
      child: Text(
        '${skipped.length} left out '
        '(no saved example, or not an HTTP request): $names'
        '${skipped.length > 12 ? '…' : ''}',
        style: TextStyle(color: Palette.textDim, fontSize: 12),
      ),
    );
  }
}

class _ChoosingHelp extends StatelessWidget {
  const _ChoosingHelp();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 12, 14, 20),
    child: Text(
      'A route with several examples answers with its first 2xx example. '
      'Send the header x-mock-response-code: 404 (or x-mock-response-name: '
      'the example\'s name) to get another one. In examples, '
      '{{\$path.id}}, {{\$query.page}}, {{\$body.name}} and {{\$guid}} are '
      'filled in from each request.',
      style: TextStyle(color: Palette.textDim, fontSize: 12, height: 1.4),
    ),
  );
}

class _HowToAddExamples extends StatelessWidget {
  const _HowToAddExamples({required this.skipped});
  final List<MockSkipped> skipped;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(24),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.dns_outlined, size: 32, color: Palette.textDim),
        const SizedBox(height: 12),
        const Text(
          'This collection has no saved examples yet',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        Text(
          'The mock server answers with the response examples saved on a '
          'collection\'s requests.\n\n'
          '1. Open a request of this collection and send it.\n'
          '2. In the response, choose "Save as example" '
          '(or add one by hand from the request\'s examples).\n'
          '3. Come back here and press Start.\n\n'
          'Collections imported from Postman or OpenAPI keep the examples '
          'their files had.',
          style: TextStyle(color: Palette.textDim, fontSize: 13, height: 1.45),
        ),
        if (skipped.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            '${skipped.length} '
            '${skipped.length == 1 ? 'request is' : 'requests are'} '
            'waiting for an example.',
            style: TextStyle(color: Palette.textDim, fontSize: 12.5),
          ),
        ],
      ],
    ),
  );
}

class _NoCollections extends StatelessWidget {
  const _NoCollections();

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(
        'There is no collection to serve yet. Save a request to a '
        'collection, send it and save the response as an example; the mock '
        'server then answers with it.',
        textAlign: TextAlign.center,
        style: TextStyle(color: Palette.textDim, fontSize: 13, height: 1.45),
      ),
    ),
  );
}

/// The requests the server answered, newest first. Rebuilds a few times a
/// second at most, however busy the server is.
class _LogPane extends StatelessWidget {
  const _LogPane({required this.mock, required this.slivers});

  final MockController mock;

  /// True returns a sliver for an outer scroll view (phones); false a
  /// scroll view of its own (the wide layout's right half).
  final bool slivers;

  @override
  Widget build(BuildContext context) {
    final body = ValueListenableBuilder<int>(
      valueListenable: mock.activity,
      builder: (context, _, _) {
        final log = mock.log;
        final n = log?.length ?? 0;
        final header = Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  !mock.running
                      ? 'Requests appear here while the server runs.'
                      : mock.total == 0
                      ? 'No requests yet.'
                      : '${mock.total} answered'
                            '${mock.total > mock.matched ? ', ${mock.total - mock.matched} without a route' : ''}'
                            '${mock.total > n ? ' (newest $n shown)' : ''}',
                  style: TextStyle(
                    color: Palette.textDim,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        );
        final list = SliverList.builder(
          itemCount: n,
          itemBuilder: (context, i) => _HitRow(hit: log![i]),
        );
        if (slivers) {
          return SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(child: header),
              list,
              const SliverToBoxAdapter(child: SizedBox(height: 20)),
            ],
          );
        }
        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: header),
            list,
          ],
        );
      },
    );
    return body;
  }
}

class _HitRow extends StatelessWidget {
  const _HitRow({required this.hit});
  final MockHit hit;

  static String _two(int n) => n < 10 ? '0$n' : '$n';

  @override
  Widget build(BuildContext context) {
    final t = hit.at;
    final ms = hit.micros / 1000;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 62,
            child: Text(
              '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}',
              style: TextStyle(
                color: Palette.textDim,
                fontSize: 11.5,
                fontFamily: 'monospace',
              ),
            ),
          ),
          SizedBox(
            width: 34,
            child: Text(
              '${hit.status}',
              style: TextStyle(
                color: statusColor(hit.status),
                fontSize: 12,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          SizedBox(
            width: 54,
            child: Text(
              hit.method,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: methodColor(hit.method),
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  hit.path,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.5,
                    color: Palette.text,
                  ),
                ),
                Text(
                  '${hit.reply ?? (hit.matched ? 'no such example' : 'no route')}'
                  '  ·  ${ms < 1
                      ? ms.toStringAsFixed(2)
                      : ms < 10
                      ? ms.toStringAsFixed(1)
                      : ms.round()} ms',
                  style: TextStyle(color: Palette.textDim, fontSize: 11.5),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
