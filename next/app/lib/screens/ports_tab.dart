import 'package:flutter/material.dart';

import '../app_state.dart';
import '../backend_client.dart';
import '../state/ports_model.dart';
import '../ui/app_tokens.dart';
import 'terminal/web_preview.dart';

/// Mounted only when selected, so hidden tabs never request a port list.
class PortsTab extends StatefulWidget {
  const PortsTab({super.key, required this.appState});

  final AppState appState;

  @override
  State<PortsTab> createState() => _PortsTabState();
}

class _PortsTabState extends State<PortsTab> {
  late final AppLifecycleListener _lifecycle;
  bool _current = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: _updateVisibility);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _current = ModalRoute.isCurrentOf(context) ?? true;
    _updateVisibility(WidgetsBinding.instance.lifecycleState);
  }

  void _updateVisibility(AppLifecycleState? state) {
    widget.appState.ports.setVisible(
      _current && (state == null || state == AppLifecycleState.resumed),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    widget.appState.ports.setVisible(false);
    super.dispose();
  }

  // Backends before ports.list require a real terminal for web previews.
  String? get _legacySession => widget.appState.currentTerminals
      .where((session) => !session.detached)
      .firstOrNull
      ?.id;

  Future<void> _open({int? port, bool https = false}) {
    final app = widget.appState;
    final epoch = app.backendSessionEpoch;
    final session = app.ports.issue == PortDiscoveryIssue.unsupported
        ? _legacySession
        : null;
    return showWebPreview(
      context,
      const [],
      () => app.backendSessionEpoch == epoch
          ? app.terminals.createWebPanel(session)
          : null,
      destination: port == null
          ? null
          : Uri(
              scheme: https ? 'https' : 'http',
              host: 'localhost',
              port: port,
            ),
    );
  }

  String _description(PortsModel model, bool connected, bool needsTerminal) {
    if (!connected) return 'Connect to this backend to open a port.';
    if (model.loading) return 'Checking listening ports…';
    return switch (model.issue) {
      PortDiscoveryIssue.unsupported when needsTerminal =>
        'Update this backend to list ports, or start a terminal to open a port manually.',
      PortDiscoveryIssue.unsupported =>
        'Update this backend to list ports. You can open a port through an existing terminal.',
      PortDiscoveryIssue.unavailable =>
        'Could not list ports. You can still open a web port manually.',
      null when model.ports.isEmpty =>
        'No listening ports found for this user. Start a web server or enter a port manually.',
      null => 'Only web services on localhost can be previewed.',
    };
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.appState.ports;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        final connected =
            widget.appState.connectionState == BackendConnectionState.connected;
        final needsTerminal =
            model.issue == PortDiscoveryIssue.unsupported &&
            _legacySession == null;
        final canOpen = connected && !needsTerminal && !model.loading;
        final ports = model.ports;
        return ListView.builder(
          padding: const EdgeInsets.all(AppSpacing.lg),
          itemCount: ports.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: AppSpacing.sm,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'Listening ports',
                        style: theme.textTheme.titleMedium,
                      ),
                      FilledButton.tonalIcon(
                        onPressed: canOpen ? _open : null,
                        icon: const Icon(Icons.add),
                        label: const Text('Open port'),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    _description(model, connected, needsTerminal),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.lg),
                  if (model.loading) const LinearProgressIndicator(),
                ],
              );
            }
            final port = ports[index - 1];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Divider(height: 1),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('$port', style: AppText.monoCode(context)),
                    Wrap(
                      children: [
                        for (final https in [false, true])
                          TextButton(
                            onPressed: canOpen
                                ? () => _open(port: port, https: https)
                                : null,
                            child: Text(
                              https ? 'HTTPS' : 'HTTP',
                              semanticsLabel:
                                  'Open port $port with ${https ? "HTTPS" : "HTTP"}',
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
  }
}
