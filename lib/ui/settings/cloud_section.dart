import 'package:dhiva_cloud/dhiva_cloud.dart';
import 'package:flutter/material.dart';

import '../../services/cloud/cloud_settings.dart';
import '../../state/app_state.dart';
import '../../state/cloud_controller.dart';
import '../../theme.dart';
import '../help_tip.dart';

/// What sync uploads and what never leaves the device, in one sentence.
const cloudUploadSummary =
    'Syncing uploads only the items you turn on, without passwords, '
    'tokens, cookies, secret variable values, current values or history: '
    'those never leave this device.';

/// The body of Settings > Dhiva Cloud. Signed out it explains the cloud
/// and offers Sign in, nothing else; signed in it shows the account, the
/// workspace, a switch per item (all off to begin with), Sync now and Sign
/// out. Its actions take effect at once, not on the dialog's Save.
class DhivaCloudSection extends StatefulWidget {
  const DhivaCloudSection({super.key, required this.state});

  final AppState state;

  @override
  State<DhivaCloudSection> createState() => _DhivaCloudSectionState();
}

class _DhivaCloudSectionState extends State<DhivaCloudSection> {
  final _server = TextEditingController();
  bool _editingServer = false;
  String? _serverError;

  CloudController get cloud => widget.state.cloud;

  @override
  void dispose() {
    _server.dispose();
    super.dispose();
  }

  TextStyle get _small =>
      TextStyle(fontSize: 11.5, height: 1.35, color: Palette.textDim);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([cloud, widget.state]),
    builder: (context, _) {
      if (cloud.isSignedIn &&
          cloud.workspaces == null &&
          !cloud.loadingWorkspaces &&
          cloud.workspacesError == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) cloud.loadWorkspaces();
        });
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: cloud.isSignedIn ? _signedIn() : _signedOut(),
      );
    },
  );

  // ------------------------------------------------------------ signed out

  List<Widget> _signedOut() => [
    Text(
      'Optional. Sign in to sync the collections, environments and globals '
      'you choose with your other devices. Until you sign in, ApiWorkbench '
      'sends nothing to Dhiva Labs, and signing in alone syncs nothing.',
      style: _small,
    ),
    const SizedBox(height: 6),
    Text(cloudUploadSummary, style: _small),
    const SizedBox(height: 8),
    if (_editingServer) _serverEditor() else _serverLine(editable: true),
    if (cloud.sessionEnded) ...[
      const SizedBox(height: 8),
      _notice(
        Icons.info_outline,
        'Your Dhiva Cloud session ended, so syncing stopped. Sign in again '
        'to carry on where it left off.',
        Palette.warning,
      ),
    ],
    if (cloud.signInBlockedReason case final reason?) ...[
      const SizedBox(height: 8),
      _notice(Icons.key_off_outlined, reason, Palette.warning),
    ],
    ..._error(),
    const SizedBox(height: 10),
    if (cloud.isSigningIn)
      Row(
        children: [
          const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Finish signing in in your browser…',
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          TextButton(
            onPressed: cloud.cancelSignIn,
            child: const Text('Cancel'),
          ),
        ],
      )
    else
      FilledButton.tonalIcon(
        onPressed: cloud.signInBlockedReason == null ? cloud.signIn : null,
        icon: const Icon(Icons.login, size: 16),
        label: const Text('Sign in…'),
      ),
  ];

  Widget _serverLine({required bool editable}) => Row(
    children: [
      Expanded(
        child: Text(
          'Server: ${cloud.settings.server}',
          style: _small,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      if (editable)
        TextButton(
          onPressed: () => setState(() {
            _server.text = cloud.settings.server;
            _serverError = null;
            _editingServer = true;
          }),
          child: const Text('Change'),
        ),
    ],
  );

  Widget _serverEditor() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextField(
        controller: _server,
        keyboardType: TextInputType.url,
        autocorrect: false,
        style: const TextStyle(fontSize: 13),
        decoration: InputDecoration(
          labelText: 'Server address',
          errorText: _serverError,
          suffixIcon: const HelpTip(
            'Where Dhiva Cloud runs. Change it only for a self-hosted '
            'server; nothing is sent to it until you sign in.',
            title: 'Server address',
            example: defaultCloudServer,
          ),
          suffixIconConstraints: const BoxConstraints(
            minWidth: 32,
            minHeight: 32,
          ),
        ),
        onSubmitted: (_) => _saveServer(),
      ),
      Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          TextButton(
            onPressed: () => setState(() => _editingServer = false),
            child: const Text('Cancel'),
          ),
          TextButton(onPressed: _saveServer, child: const Text('Use')),
        ],
      ),
    ],
  );

  Future<void> _saveServer() async {
    final error = await cloud.setServer(_server.text);
    if (!mounted) return;
    setState(() {
      _serverError = error;
      if (error == null) _editingServer = false;
    });
  }

  // ------------------------------------------------------------- signed in

  List<Widget> _signedIn() {
    final account = cloud.account;
    final hasWorkspace = cloud.settings.workspaceId != null;
    final state = widget.state;
    return [
      Row(
        children: [
          Icon(Icons.account_circle_outlined, size: 22, color: Palette.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  account == null || account.name.isEmpty
                      ? 'Signed in'
                      : account.name,
                  style: const TextStyle(fontSize: 13.5),
                  overflow: TextOverflow.ellipsis,
                ),
                if (account != null)
                  Text(
                    account.email,
                    style: _small,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
          TextButton(onPressed: cloud.signOut, child: const Text('Sign out')),
        ],
      ),
      _serverLine(editable: false),
      const SizedBox(height: 8),
      _workspacePicker(),
      const SizedBox(height: 10),
      Text(cloudUploadSummary, style: _small),
      const SizedBox(height: 8),
      LabelWithHelp(
        'Sync these',
        'Each item is off until you turn it on. Turning one off stops '
            'syncing it and leaves both copies as they are; deleting a synced '
            'item here deletes it on your other devices too.',
        style: TextStyle(fontSize: 12.5, color: Palette.textDim),
      ),
      const SizedBox(height: 4),
      if (state.collections.isEmpty && state.environments.isEmpty)
        Text('No collections or environments here yet.', style: _small),
      for (final c in state.collections)
        _switchRow(
          c.name,
          'Collection · ${c.requests.length} '
          'request${c.requests.length == 1 ? '' : 's'}',
          cloud.settings.collections.contains(c.id),
          hasWorkspace ? (v) => cloud.setCollectionSync(c.id, v) : null,
        ),
      for (final e in state.environments)
        _switchRow(
          e.name,
          'Environment · ${e.variables.length} '
          'variable${e.variables.length == 1 ? '' : 's'}',
          cloud.settings.environments.contains(e.id),
          hasWorkspace ? (v) => cloud.setEnvironmentSync(e.id, v) : null,
        ),
      _switchRow(
        'Globals',
        '${state.globals.length} '
            'variable${state.globals.length == 1 ? '' : 's'}',
        cloud.settings.globals,
        hasWorkspace ? cloud.setGlobalsSync : null,
      ),
      _switchRow(
        'From other devices',
        'Bring here the collections and environments your other devices '
            'sync to this workspace, and keep them in sync.',
        cloud.settings.receive,
        hasWorkspace ? cloud.setReceive : null,
      ),
      const SizedBox(height: 10),
      Row(
        children: [
          FilledButton.tonalIcon(
            onPressed: cloud.isSyncOn && !cloud.syncing ? cloud.syncNow : null,
            icon: const Icon(Icons.sync, size: 16),
            label: const Text('Sync now'),
          ),
          const SizedBox(width: 10),
          Expanded(child: Text(_status(), style: _small)),
        ],
      ),
      ..._problems(),
      ..._conflicts(),
      ..._error(),
    ];
  }

  Widget _workspacePicker() {
    final list = cloud.workspaces;
    if (cloud.workspacesError case final error?) {
      return Row(
        children: [
          Expanded(
            child: Text(
              'Workspaces could not be loaded: $error',
              style: _small.copyWith(color: Palette.warning),
            ),
          ),
          TextButton(
            onPressed: cloud.loadWorkspaces,
            child: const Text('Retry'),
          ),
        ],
      );
    }
    if (list == null) {
      return Text(
        cloud.settings.workspaceName == null
            ? 'Loading workspaces…'
            : 'Workspace: ${cloud.settings.workspaceName}',
        style: _small,
      );
    }
    if (list.isEmpty) {
      return Text('This account has no workspace yet.', style: _small);
    }
    final chosen = cloud.workspace;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DropdownButtonFormField<String>(
          key: ValueKey(chosen?.id),
          initialValue: chosen?.id,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Workspace'),
          style: TextStyle(fontSize: 13, color: Palette.text),
          items: [
            for (final w in list)
              DropdownMenuItem(
                value: w.id,
                child: Text(w.name, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (id) {
            for (final w in list) {
              if (w.id == id) cloud.chooseWorkspace(w);
            }
          },
        ),
        if (chosen == null && cloud.settings.workspaceId != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'The workspace "${cloud.settings.workspaceName ?? ''}" is no '
              'longer open to this account. Pick another to keep syncing.',
              style: _small.copyWith(color: Palette.warning),
            ),
          ),
        if (chosen != null && !chosen.canWrite)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'You can view this workspace but not change it: items arrive '
              'here, and edits made here stay on this device.',
              style: _small,
            ),
          ),
      ],
    );
  }

  String _status() {
    if (cloud.syncing) return 'Syncing…';
    final r = cloud.lastReport;
    final at = cloud.lastSyncAt;
    if (r == null || at == null) {
      return cloud.isSyncOn
          ? 'Sync is on.'
          : 'Turn an item on to start syncing.';
    }
    final time =
        '${at.hour.toString().padLeft(2, '0')}:'
        '${at.minute.toString().padLeft(2, '0')}';
    final failure = r.failure;
    if (failure != null) return 'Sync at $time stopped: ${failure.message}';
    final parts = [
      if (r.pushed.isNotEmpty) '${r.pushed.length} uploaded',
      if (r.pulled.isNotEmpty) '${r.pulled.length} downloaded',
      if (r.deleted.isNotEmpty) '${r.deleted.length} deleted',
    ];
    return 'Synced at $time${parts.isEmpty ? '' : ': ${parts.join(', ')}'}.';
  }

  List<Widget> _problems() {
    final errors = cloud.lastReport?.errors ?? const <DocSyncError>[];
    if (errors.isEmpty) return const [];
    return [
      const SizedBox(height: 6),
      _notice(
        Icons.error_outline,
        '${errors.length} item${errors.length == 1 ? '' : 's'} could not '
        'sync and will be tried again: ${errors.first.error.message}',
        Palette.warning,
      ),
    ];
  }

  List<Widget> _conflicts() {
    if (cloud.conflicts.isEmpty) return const [];
    return [
      const SizedBox(height: 10),
      Text('Conflicts', style: TextStyle(fontSize: 12.5, color: Palette.text)),
      const SizedBox(height: 4),
      for (final c in cloud.conflicts.take(5))
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: _notice(Icons.call_split, c.text, Palette.textDim),
        ),
    ];
  }

  List<Widget> _error() {
    final error = cloud.error;
    if (error == null) return const [];
    return [
      const SizedBox(height: 8),
      _notice(Icons.error_outline, error, Palette.warning),
    ];
  }

  Widget _notice(IconData icon, String text, Color color) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Icon(icon, size: 16, color: color),
      const SizedBox(width: 8),
      Expanded(child: Text(text, style: _small)),
    ],
  );

  Widget _switchRow(
    String title,
    String subtitle,
    bool value,
    ValueChanged<bool>? onChanged,
  ) => Row(
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(fontSize: 13.5),
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 2),
            Text(subtitle, style: _small),
          ],
        ),
      ),
      Switch(value: value, onChanged: onChanged),
    ],
  );
}
