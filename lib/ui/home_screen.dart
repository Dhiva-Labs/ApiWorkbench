import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../state/app_state.dart';
import '../theme.dart';
import 'adaptive.dart';
import 'app_menu.dart';
import 'chaos_effects.dart';
import 'console_panel.dart';
import 'cookies_dialog.dart';
import 'export_dialog.dart';
import 'help_tip.dart';
import 'import_dialog.dart';
import 'mock_server_screen.dart';
import 'logo.dart';
import 'mode_toggle.dart';
import 'protocols/protocol_view.dart';
import 'protocols/protocol_widgets.dart' show saveOrAsk;
import 'request_editor.dart';
import 'response_view.dart';
import 'script_consent_dialog.dart';
import 'sidebar.dart';

Widget _responseArea(AppState state, RequestTab tab) => ChaosEffects(
  enabled: state.settings.chaosMode,
  scope: tab.id,
  trigger: tab.response,
  statusCode: tab.response?.statusCode ?? 0,
  isError: tab.response?.error != null,
  // Fades only when the tab, its loading state or its response changes;
  // ResponseView keeps a snapshot, so the outgoing view shows the old state.
  child: AnimatedSwitcher(
    duration: const Duration(milliseconds: 180),
    child: ResponseView(
      key: ValueKey(
        '${tab.id}-${tab.loading}-${identityHashCode(tab.response)}',
      ),
      tab: tab,
    ),
  ),
);

/// Saves the active tab into its collection (Ctrl+S). Tabs that were never
/// saved need the editor's Save… dialog to pick a collection.
void _quickSave(BuildContext context, AppState state) {
  final tab = state.activeTab;
  final col = state.collectionById(tab?.sourceCollectionId);
  final messenger = ScaffoldMessenger.of(context);
  if (col == null) {
    messenger.showSnackBar(
      const SnackBar(
        content: Text('Use Save… above the URL to choose a collection.'),
      ),
    );
    return;
  }
  state.saveActiveTo(col);
  messenger.showSnackBar(SnackBar(content: Text('Saved to "${col.name}"')));
}

/// The key of a tab's editor. It changes with the tab and also when the
/// tab's request object is replaced (Sync from spec, a restored version), so
/// the editor starts over with the new request instead of keeping the old
/// text in its fields and writing it back on the next keystroke.
Key _editorKey(RequestTab tab) => ObjectKey(tab.request);

enum _CloseChoice { save, discard }

/// Closes the tab at [index]. A tab with unsaved edits asks first: Save
/// (the usual save, which asks for a collection when the request has none),
/// Discard or Cancel. Returns false when the tab stays open.
Future<bool> _closeTabAsking(
  BuildContext context,
  AppState state,
  int index,
) async {
  if (index < 0 || index >= state.tabs.length) return false;
  final tab = state.tabs[index];
  if (tab.dirty) {
    // Show the tab the question is about; saving works on the active tab.
    if (state.activeTabIndex != index) state.selectTab(index);
    final r = tab.request;
    final name = r.name == 'Untitled request' && r.url.isNotEmpty
        ? r.url
        : r.name;
    final choice = await showDialog<_CloseChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Close without saving?'),
        content: SizedBox(
          width: 400,
          child: Text(
            '"$name" has changes that are not saved. Closing the tab '
            'discards them.',
            style: const TextStyle(height: 1.45),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx, _CloseChoice.discard),
            child: const Text('Discard'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, _CloseChoice.save),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (choice == null || !context.mounted) return false;
    if (choice == _CloseChoice.save) {
      if (state.activeTab != tab) return false;
      await saveOrAsk(context, state, tab);
      if (tab.dirty) return false; // choosing a collection was cancelled
    }
  }
  final at = state.tabs.indexOf(tab);
  if (at >= 0) state.closeTab(at);
  return true;
}

/// Back on the home screen while tabs have unsaved edits. A drawer or
/// another layer of the page closes as usual. Otherwise each unsaved tab
/// asks as it does when closed, and the app is left only once none remains.
Future<void> _leaveAsking(BuildContext context, AppState state) async {
  if (ModalRoute.of(context)?.willHandlePopInternally ?? false) {
    Navigator.of(context).pop();
    return;
  }
  while (true) {
    final unsaved = state.tabs.indexWhere((t) => t.dirty);
    if (unsaved < 0) break;
    if (!context.mounted) return;
    if (!await _closeTabAsking(context, state, unsaved)) return;
  }
  await SystemNavigator.pop();
}

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    if (!state.loaded) {
      return Scaffold(
        body: state.loadError == null
            ? const Center(child: CircularProgressIndicator(strokeWidth: 2.5))
            : _LoadFailed(state: state),
      );
    }
    // Sending from an imported collection asks before its scripts run.
    state.askScriptConsent = (q) => showScriptConsentDialog(context, q);
    final shortcuts = <LogicalKeyboardKey, VoidCallback>{
      LogicalKeyboardKey.enter: () => state.sendActive(),
      LogicalKeyboardKey.keyT: () => state.newTab(),
      LogicalKeyboardKey.keyW: () =>
          _closeTabAsking(context, state, state.activeTabIndex),
      LogicalKeyboardKey.keyS: () => _quickSave(context, state),
      LogicalKeyboardKey.keyO: () => showImportDialog(context),
      LogicalKeyboardKey.keyF: () => responseFindRequests.value++,
    };
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    return _StorageNotices(
      state: state,
      child: _shell(context, state, shortcuts, mac),
    );
  }

  Widget _shell(
    BuildContext context,
    AppState state,
    Map<LogicalKeyboardKey, VoidCallback> shortcuts,
    bool mac,
  ) {
    return PopScope(
      // Android's Back button would leave the app; with unsaved tabs it
      // asks first.
      canPop: !state.tabs.any((t) => t.dirty),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leaveAsking(context, state);
      },
      child: CallbackShortcuts(
        bindings: {
          for (final s in shortcuts.entries) ...{
            SingleActivator(s.key, control: true): s.value,
            // Mac keyboards use Cmd for these; Ctrl works there as well.
            if (mac) SingleActivator(s.key, meta: true): s.value,
          },
        },
        child: FocusScope(
          autofocus: true,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide =
                  constraints.maxWidth >= 900 && constraints.maxHeight >= 600;
              return wide ? const _DesktopLayout() : const _MobileLayout();
            },
          ),
        ),
      ),
    );
  }
}

/// Tells the user about two things the storage cannot fix by itself: data
/// files it set aside at start (once, in a dialog that names them), and
/// saves that are failing (a banner, for as long as they fail).
class _StorageNotices extends StatefulWidget {
  const _StorageNotices({required this.state, required this.child});

  final AppState state;
  final Widget child;

  @override
  State<_StorageNotices> createState() => _StorageNoticesState();
}

class _StorageNoticesState extends State<_StorageNotices> {
  bool _bannerShown = false;

  @override
  void initState() {
    super.initState();
    widget.state.saveError.addListener(_saveErrorChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _saveErrorChanged();
      if (widget.state.setAsideFiles.isNotEmpty) _tellSetAside();
    });
  }

  @override
  void dispose() {
    widget.state.saveError.removeListener(_saveErrorChanged);
    super.dispose();
  }

  void _saveErrorChanged() {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final error = widget.state.saveError.value;
    if (_bannerShown) {
      messenger.hideCurrentMaterialBanner();
      _bannerShown = false;
    }
    if (error == null) return;
    _bannerShown = true;
    messenger.showMaterialBanner(
      MaterialBanner(
        backgroundColor: Palette.delete.withValues(alpha: 0.12),
        leading: Icon(Icons.save_outlined, color: Palette.delete),
        content: Text(
          'Your changes are not being saved. $error. Free some disk space '
          'or check the data folder; saving is tried again with your next '
          'change.',
          style: TextStyle(fontSize: 12.5, color: Palette.text),
        ),
        actions: [
          TextButton(
            onPressed: () {
              messenger.hideCurrentMaterialBanner();
              _bannerShown = false;
            },
            child: const Text('Hide'),
          ),
        ],
      ),
    );
  }

  Future<void> _tellSetAside() async {
    final files = List.of(widget.state.setAsideFiles);
    final folder = widget.state.dataFolder;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Some saved data could not be read'),
        content: SizedBox(
          width: 460,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'ApiWorkbench started without what these files hold, '
                'because they were damaged or not in the form it expects. '
                'Nothing was deleted: each file was kept under a new name.',
                style: TextStyle(height: 1.45),
              ),
              const SizedBox(height: 10),
              for (final f in files)
                SelectableText(
                  f,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.5,
                  ),
                ),
              if (folder != null) ...[
                const SizedBox(height: 10),
                const Text('They are in this folder:'),
                SelectableText(
                  folder,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.5,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Text(
                'To try a file again, close ApiWorkbench, repair the file '
                'and give it back its name without the ".damaged-…" ending.',
                style: TextStyle(color: Palette.textDim, height: 1.45),
              ),
            ],
          ),
        ),
        actions: [
          if (folder != null)
            TextButton(
              onPressed: () => Clipboard.setData(ClipboardData(text: folder)),
              child: const Text('Copy folder path'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Shown instead of the app when the saved data could not be read at
/// start: where the data is, that it was left as it is, and Retry.
class _LoadFailed extends StatelessWidget {
  const _LoadFailed({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final folder = state.dataFolder;
    final body = TextStyle(fontSize: 13, color: Palette.textDim, height: 1.45);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: Palette.delete.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(
                  Icons.error_outline,
                  color: Palette.delete,
                  size: 26,
                ),
              ),
              const SizedBox(height: 14),
              Text(
                'Your saved data could not be opened',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: Palette.text,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                folder == null
                    ? 'ApiWorkbench could not read one of the files in its '
                          'data folder. The files were not changed.'
                    : 'ApiWorkbench could not read one of the files in its '
                          'data folder. The files were not changed. The '
                          'folder is:',
                textAlign: TextAlign.center,
                style: body,
              ),
              if (folder != null) ...[
                const SizedBox(height: 8),
                SelectableText(
                  folder,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontFamily: 'monospace',
                    color: Palette.text,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                'Close any other ApiWorkbench window, or put back a copy of '
                'the folder from a backup, then try again.',
                textAlign: TextAlign.center,
                style: body,
              ),
              const SizedBox(height: 10),
              SelectableText(
                'Details: ${state.loadError}',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11.5, color: Palette.textDim),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: state.retryLoad,
                icon: const Icon(Icons.refresh, size: 17),
                label: const Text('Retry'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------- Desktop / tablet ----------------

class _DesktopLayout extends StatefulWidget {
  const _DesktopLayout();

  @override
  State<_DesktopLayout> createState() => _DesktopLayoutState();
}

class _DesktopLayoutState extends State<_DesktopLayout> {
  SidebarSection _section = SidebarSection.collections;
  bool _panelOpen = true;
  bool _consoleOpen = false;

  // Drag state lives in notifiers so a drag rebuilds only the sized boxes,
  // not the side panel, editor and response (a large response would make
  // every drag frame expensive).
  final _panelWidth = ValueNotifier<double>(300);
  final _split = ValueNotifier<double>(0.55); // editor's share of the height
  final _consoleHeight = ValueNotifier<double>(220);

  @override
  void dispose() {
    _panelWidth.dispose();
    _split.dispose();
    _consoleHeight.dispose();
    super.dispose();
  }

  /// The console may grow until the editor and response above it still
  /// have the room their splitter needs (about 250 px plus the top bar).
  double _maxConsoleHeight(BuildContext context) =>
      math.max(120.0, MediaQuery.sizeOf(context).height - 340);

  void _select(SidebarSection s) => setState(() {
    if (s == _section) {
      _panelOpen = !_panelOpen; // re-clicking the active item collapses
    } else {
      _section = s;
      _panelOpen = true;
    }
  });

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final tab = state.activeTab!;
    final http = tab.request.kind == RequestKind.http;
    final editor = ColoredBox(
      color: Palette.surface,
      child: http
          ? RequestEditor(key: _editorKey(tab), tab: tab)
          : ProtocolEditor(key: _editorKey(tab), tab: tab),
    );
    final response = ColoredBox(
      color: Palette.surface,
      child: http
          ? _responseArea(state, tab)
          : ProtocolMessages(key: ValueKey('${tab.id}-log'), tab: tab),
    );
    return Scaffold(
      body: Row(
        children: [
          _NavRail(
            section: _section,
            panelOpen: _panelOpen,
            onSelect: _select,
            consoleOpen: _consoleOpen,
            onToggleConsole: () => setState(() => _consoleOpen = !_consoleOpen),
          ),
          if (_panelOpen) ...[
            ValueListenableBuilder<double>(
              valueListenable: _panelWidth,
              builder: (context, width, panel) =>
                  SizedBox(width: width, child: panel),
              child: ColoredBox(
                color: Palette.surface,
                child: Sidebar(section: _section),
              ),
            ),
            // Drag to resize the side panel.
            MouseRegion(
              cursor: SystemMouseCursors.resizeColumn,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragUpdate: (d) => _panelWidth.value =
                    (_panelWidth.value + d.delta.dx).clamp(220.0, 520.0),
                child: SizedBox(
                  width: 5,
                  child: Center(
                    child: VerticalDivider(width: 1, color: Palette.border),
                  ),
                ),
              ),
            ),
          ],
          Expanded(
            child: Column(
              children: [
                _TopBar(
                  onManageEnvironments: () =>
                      _select(SidebarSection.environments),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, box) => ValueListenableBuilder<double>(
                      valueListenable: _split,
                      builder: (context, split, _) {
                        // Each pane keeps 120 px, or half of what there is
                        // when that is less than both need (the keyboard
                        // and the console open on a tablet).
                        final room = math.max(0.0, box.maxHeight - 9);
                        final least = math.min(120.0, room / 2);
                        final editorH = (room * split).clamp(
                          least,
                          room - least,
                        );
                        return Column(
                          children: [
                            SizedBox(height: editorH, child: editor),
                            // Draggable splitter between editor and response.
                            MouseRegion(
                              cursor: SystemMouseCursors.resizeRow,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onVerticalDragUpdate: (d) => _split.value =
                                    (_split.value +
                                            d.delta.dy / (box.maxHeight - 9))
                                        .clamp(0.2, 0.85),
                                child: const _SplitHandle(),
                              ),
                            ),
                            Expanded(child: response),
                          ],
                        );
                      },
                    ),
                  ),
                ),
                if (_consoleOpen) ...[
                  // Draggable splitter above the console, like the one
                  // between editor and response.
                  MouseRegion(
                    cursor: SystemMouseCursors.resizeRow,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onVerticalDragUpdate: (d) => _consoleHeight.value =
                          (_consoleHeight.value - d.delta.dy).clamp(
                            120.0,
                            _maxConsoleHeight(context),
                          ),
                      child: const _SplitHandle(),
                    ),
                  ),
                  ValueListenableBuilder<double>(
                    valueListenable: _consoleHeight,
                    // Built once: dragging resizes the box only.
                    child: ColoredBox(
                      color: Palette.surface,
                      child: ConsolePanel(
                        onClose: () => setState(() => _consoleOpen = false),
                      ),
                    ),
                    builder: (context, h, panel) => SizedBox(
                      height: h.clamp(120.0, _maxConsoleHeight(context)),
                      child: panel,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SplitHandle extends StatelessWidget {
  const _SplitHandle();

  @override
  Widget build(BuildContext context) => Container(
    height: 9,
    decoration: BoxDecoration(
      color: Palette.bg,
      border: Border.symmetric(horizontal: BorderSide(color: Palette.border)),
    ),
    child: Center(
      child: Container(
        width: 36,
        height: 3,
        decoration: BoxDecoration(
          color: Palette.textDim.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(2),
        ),
      ),
    ),
  );
}

/// Far-left navigation: sections on top, workspace actions at the bottom.
class _NavRail extends StatelessWidget {
  const _NavRail({
    required this.section,
    required this.panelOpen,
    required this.onSelect,
    required this.consoleOpen,
    required this.onToggleConsole,
  });

  final SidebarSection section;
  final bool panelOpen;
  final ValueChanged<SidebarSection> onSelect;
  final bool consoleOpen;
  final VoidCallback onToggleConsole;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Container(
      width: 76,
      decoration: BoxDecoration(
        color: Palette.rail,
        border: Border(right: BorderSide(color: Palette.border)),
      ),
      child: Column(
        children: [
          const SizedBox(height: 12),
          const Tooltip(message: 'ApiWorkbench', child: LogoMark(size: 38)),
          const SizedBox(height: 18),
          for (final s in SidebarSection.values)
            _RailItem(
              icon: s.icon,
              label: s == SidebarSection.environments ? 'Envs' : s.label,
              tooltip: s.label,
              help:
                  switch (s) {
                    SidebarSection.collections =>
                      'Your saved requests, organised in collections and '
                          'folders. Open, run or load-test them from here.',
                    SidebarSection.environments =>
                      'Sets of {{variables}} like baseUrl or token. Pick one to '
                          'send the same requests to a different server.',
                    SidebarSection.history =>
                      'The last 100 requests you sent, with status and time. '
                          'Click one to reopen it.',
                  } +
                  (panelOpen && s == section
                      ? ' Click again to hide the side panel.'
                      : ''),
              selected: panelOpen && s == section,
              badge:
                  s == SidebarSection.environments &&
                      state.activeEnvironment != null
                  ? true
                  : null,
              onTap: () => onSelect(s),
            ),
          const Spacer(),
          _RailItem(
            icon: Icons.terminal,
            label: 'Console',
            tooltip: 'Console',
            help:
                'Every request and response on the wire, redirects '
                'included, plus console.log output from scripts.',
            selected: consoleOpen,
            onTap: onToggleConsole,
          ),
          ListenableBuilder(
            listenable: state.mock,
            builder: (context, _) => _RailItem(
              icon: Icons.dns_outlined,
              label: 'Mock',
              tooltip: state.mock.running
                  ? 'Mock server (running on port ${state.mock.port})'
                  : 'Mock server',
              help:
                  'Serve a collection\'s saved response examples from a '
                  'local address, to build against an API before it exists. '
                  'A dot shows while it is running.',
              badge: state.mock.running ? true : null,
              onTap: () => showMockServer(context),
            ),
          ),
          _RailItem(
            icon: Icons.cookie_outlined,
            label: 'Cookies',
            tooltip: 'Cookies',
            help:
                'The cookie jar: cookies servers set, sent back to them on '
                'later requests. Browse, edit or delete them.',
            onTap: () => showCookieManager(context),
          ),
          _RailItem(
            icon: Icons.download_outlined,
            label: 'Import',
            tooltip: 'Import',
            help:
                'Bring in Postman collections, environments and data '
                'exports, or an ApiWorkbench workspace. Shortcut: Ctrl+O.',
            onTap: () => showImportDialog(context),
          ),
          _RailItem(
            icon: Icons.upload_outlined,
            label: 'Export',
            tooltip: 'Export',
            help:
                'Save collections and environments as an ApiWorkbench '
                'workspace, Postman or OpenAPI files.',
            onTap: () => showExportDialog(context),
          ),
          _RailItem(
            icon: Palette.isDark
                ? Icons.light_mode_outlined
                : Icons.dark_mode_outlined,
            label: Palette.isDark ? 'Light' : 'Dark',
            tooltip: Palette.isDark ? 'Light mode' : 'Dark mode',
            help:
                'Switch the Teal theme between light and dark. More '
                'options are in Settings.',
            onTap: () {
              final s = state.settings
                ..theme = AppThemeId.teal
                ..themeMode = Palette.isDark
                    ? ThemeModePref.light
                    : ThemeModePref.dark;
              state.updateSettings(s);
            },
          ),
          _RailItem(
            icon: Icons.settings_outlined,
            label: 'Settings',
            tooltip: 'Settings',
            help:
                'Theme, HTTP version, timeouts, certificate checks and '
                'Focus or Chaos mode.',
            onTap: () => showSettingsDialog(context),
          ),
          const SizedBox(height: 10),
        ],
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.help = '',
    this.selected = false,
    this.badge,
  });

  /// Explanation shown under [tooltip] in the hover card.
  final String help;

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool selected;
  final bool? badge;

  @override
  Widget build(BuildContext context) {
    final color = selected ? Palette.accent : Palette.textDim;
    return HelpHover(
      help,
      title: tooltip,
      essential: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 8),
        child: Material(
          color: selected ? Palette.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: onTap,
            child: SizedBox(
              width: 60,
              height: 52,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Badge(
                    isLabelVisible: badge == true,
                    smallSize: 7,
                    backgroundColor: Palette.success,
                    child: Icon(icon, size: 21, color: color),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.fade,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: color,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Request tabs, then the environment picker and Focus/Chaos toggle.
class _TopBar extends StatelessWidget {
  const _TopBar({this.onManageEnvironments});

  final VoidCallback? onManageEnvironments;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 44,
      decoration: BoxDecoration(
        color: Palette.bg,
        border: Border(bottom: BorderSide(color: Palette.border)),
      ),
      child: Row(
        children: [
          const Expanded(child: _TabStrip()),
          const SizedBox(width: 8),
          EnvironmentPicker(onManage: onManageEnvironments),
          const SizedBox(width: 8),
          const ModeToggle(compact: true),
          const SizedBox(width: 10),
        ],
      ),
    );
  }
}

/// Compact dropdown for the active environment.
class EnvironmentPicker extends StatelessWidget {
  const EnvironmentPicker({super.key, this.onManage, this.maxWidth = 220});

  final VoidCallback? onManage;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final env = state.activeEnvironment;
    return PopupMenuButton<String>(
      tooltip:
          'Environment: the set of {{variables}} your requests use, such as '
          'baseUrl or token. Switch to send the same requests to local, '
          'staging or production.',
      onSelected: (v) {
        if (v == '__manage') {
          onManage?.call();
        } else {
          state.setActiveEnvironment(v.isEmpty ? null : v);
        }
      },
      itemBuilder: (_) => [
        CheckedPopupMenuItem(
          value: '',
          checked: env == null,
          child: const Text('No environment'),
        ),
        for (final e in state.environments)
          CheckedPopupMenuItem(
            value: e.id,
            checked: env?.id == e.id,
            child: Text(e.name),
          ),
        if (onManage != null) ...[
          const PopupMenuDivider(),
          const PopupMenuItem(
            value: '__manage',
            child: Text('Manage environments'),
          ),
        ],
      ],
      child: Padding(
        // A 44 px tap target on touch screens around the 30 px pill.
        padding: EdgeInsets.symmetric(vertical: isTouch(context) ? 7 : 0),
        child: Container(
          height: 30,
          constraints: BoxConstraints(maxWidth: maxWidth),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: env == null ? Colors.transparent : Palette.accentSoft,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: env == null ? Palette.border : Palette.accent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.public,
                size: 15,
                color: env == null ? Palette.textDim : Palette.accent,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  env?.name ?? 'No environment',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: env == null ? Palette.textDim : Palette.text,
                    fontWeight: env == null ? FontWeight.w400 : FontWeight.w600,
                  ),
                ),
              ),
              Icon(Icons.arrow_drop_down, size: 18, color: Palette.textDim),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------- Mobile ----------------

class _MobileLayout extends StatefulWidget {
  const _MobileLayout();

  @override
  State<_MobileLayout> createState() => _MobileLayoutState();
}

class _MobileLayoutState extends State<_MobileLayout> {
  int _section = 0;

  /// Tabs whose current send was already answered with a switch to the
  /// Response page, so going back to the request while it loads sticks.
  final _sendShown = Expando<bool>('send shown');

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final tab = state.activeTab!;
    // Send shows the Response page, where the answer arrives.
    if (!tab.loading) {
      _sendShown[tab] = null;
    } else if (_sendShown[tab] != true) {
      _sendShown[tab] = true;
      _section = 1;
    }
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final compactKeyboard =
        keyboardOpen && MediaQuery.sizeOf(context).height < 500;
    return Scaffold(
      appBar: compactKeyboard
          ? null
          : AppBar(
              titleSpacing: 0,
              title: const Row(
                children: [
                  LogoMark(size: 26),
                  SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      'ApiWorkbench',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              actions: [
                EnvironmentPicker(
                  maxWidth: MediaQuery.sizeOf(context).width * 0.42,
                ),
                const SizedBox(width: 4),
                const AppMenuButton(),
              ],
            ),
      drawer: Drawer(
        child: SafeArea(
          child: Sidebar(
            onRequestOpened: () {
              setState(() => _section = 0);
              Navigator.of(context).maybePop();
            },
          ),
        ),
      ),
      bottomNavigationBar: keyboardOpen
          ? null
          : NavigationBar(
              selectedIndex: _section,
              onDestinationSelected: (index) {
                FocusManager.instance.primaryFocus?.unfocus();
                setState(() => _section = index);
              },
              destinations: [
                const NavigationDestination(
                  icon: Icon(Icons.edit_outlined),
                  selectedIcon: Icon(Icons.edit),
                  label: 'Request',
                ),
                NavigationDestination(
                  icon: Badge(
                    isLabelVisible: tab.loading || tab.response != null,
                    label: Text(
                      tab.loading ? '…' : '${tab.response?.statusCode ?? ''}',
                    ),
                    child: const Icon(Icons.data_object),
                  ),
                  selectedIcon: const Icon(Icons.data_object),
                  label: 'Response',
                ),
              ],
            ),
      body: SafeArea(
        top: compactKeyboard,
        bottom: false,
        child: Column(
          children: [
            if (!compactKeyboard)
              Container(
                // Tabs get the strip's height minus 6 px: 46 on touch.
                height: isTouch(context) ? 52 : 48,
                color: Palette.bg,
                child: const _TabStrip(),
              ),
            if (tab.loading)
              const LinearProgressIndicator(minHeight: 2)
            else
              Divider(height: 1, color: Palette.border),
            Expanded(
              child: ColoredBox(
                color: Palette.surface,
                child: tab.request.kind != RequestKind.http
                    ? (_section == 0
                          ? ProtocolEditor(key: _editorKey(tab), tab: tab)
                          : ProtocolMessages(
                              key: ValueKey('${tab.id}-log'),
                              tab: tab,
                            ))
                    : _section == 0
                    ? RequestEditor(key: _editorKey(tab), tab: tab)
                    : _responseArea(state, tab),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------- Open-request tab strip ----------------

class _TabStrip extends StatelessWidget {
  const _TabStrip();

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final touch = isTouch(context);
    return Row(
      children: [
        Flexible(
          child: ListView.builder(
            shrinkWrap: true,
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(left: 6, top: 6),
            itemCount: state.tabs.length,
            itemBuilder: (_, i) {
              final t = state.tabs[i];
              final active = i == state.activeTabIndex;
              final title =
                  t.request.name == 'Untitled request' &&
                      t.request.url.isNotEmpty
                  ? t.request.url
                  : t.request.name;
              return Padding(
                padding: const EdgeInsets.only(right: 2),
                child: Material(
                  color: active ? Palette.surface : Colors.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(8),
                    ),
                    side: active
                        ? BorderSide(color: Palette.border)
                        : BorderSide.none,
                  ),
                  child: InkWell(
                    borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(8),
                    ),
                    onTap: () => state.selectTab(i),
                    child: HelpHover(
                      [
                        t.request.kind == RequestKind.http
                            ? httpMethodHelp(t.request.method).message
                            : '${t.request.kind.label} connection.',
                        t.request.url.isEmpty
                            ? 'No URL yet.'
                            : 'Address: ${t.request.url}',
                        if (t.dirty) 'Has unsaved changes (Ctrl+S to save).',
                      ].join('\n'),
                      title: '${requestBadge(t.request)} ${t.request.name}',
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 230),
                        padding: const EdgeInsets.only(left: 12, right: 2),
                        decoration: BoxDecoration(
                          border: Border(
                            top: BorderSide(
                              width: 2,
                              color: active
                                  ? Palette.accent
                                  : Colors.transparent,
                            ),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              requestBadge(t.request),
                              style: TextStyle(
                                color: requestBadgeColor(t.request),
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(
                                title,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: active
                                      ? Palette.text
                                      : Palette.textDim,
                                  fontWeight: active
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                            ),
                            if (t.dirty)
                              Padding(
                                padding: const EdgeInsets.only(left: 5),
                                child: Icon(
                                  Icons.circle,
                                  size: 7,
                                  color: Palette.warning,
                                ),
                              ),
                            IconButton(
                              tooltip: 'Close (Ctrl+W)',
                              padding: EdgeInsets.zero,
                              constraints: BoxConstraints.tight(
                                Size.square(touch ? minTouchTarget : 32),
                              ),
                              icon: Icon(
                                Icons.close,
                                size: 14,
                                color: Palette.textDim,
                              ),
                              onPressed: () =>
                                  _closeTabAsking(context, state, i),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        IconButton(
          tooltip: 'New request tab (Ctrl+T)',
          icon: Icon(Icons.add, size: 19, color: Palette.textDim),
          onPressed: () => state.newTab(),
        ),
        PopupMenuButton<RequestKind>(
          tooltip: 'New WebSocket, Socket.IO, MQTT, SSE or gRPC tab',
          icon: Icon(Icons.expand_more, size: 18, color: Palette.textDim),
          onSelected: (k) => state.newTab(newRequestOfKind(k)),
          itemBuilder: (_) => [
            for (final k in RequestKind.values)
              PopupMenuItem(value: k, child: Text(k.label)),
          ],
        ),
      ],
    );
  }
}
