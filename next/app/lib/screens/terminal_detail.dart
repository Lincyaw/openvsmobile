// Full-screen terminal detail view. Pushed as a root-level MaterialPageRoute
// from the Terminal-tab session list, so the home shell's bottom nav and
// workspace chooser are not in the widget tree — both naturally disappear.
// System back leaves fullscreen first, then returns to the session list.
//
// PTY lifecycle is unchanged — popping the detail view does NOT call
// terminal.dispose; the live `Terminal` instance comes from
// `AppState.terminalFor`, which keeps it across rebuilds so scrollback
// survives.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import '../app_state.dart';
import '../backend_client.dart';
import '../services/terminal_gesture_host.dart';
import '../services/terminal_links.dart';
import '../settings_store.dart';
import '../state/terminal_hub.dart';
import '../ui/app_tokens.dart';
import 'terminal/_key_toolbar.dart';
import 'terminal/copy_output.dart';
import 'terminal/web_preview.dart';

class TerminalDetailScreen extends StatefulWidget {
  final AppState? appState;
  final TerminalHub? terminalHub;
  final String? backendId;
  final SettingsStore? settingsStore;
  final String sessionId;
  final String title;
  final Future<void> Function()? onOpenFiles;

  const TerminalDetailScreen({
    super.key,
    this.appState,
    this.terminalHub,
    this.backendId,
    this.settingsStore,
    required this.sessionId,
    required this.title,
    this.onOpenFiles,
  }) : assert(
         appState != null || (terminalHub != null && backendId != null),
         'TerminalDetailScreen needs AppState or TerminalHub + backendId.',
       );

  @override
  State<TerminalDetailScreen> createState() => _TerminalDetailScreenState();
}

class _TerminalDetailScreenState extends State<TerminalDetailScreen> {
  bool _fullscreen = false;

  void _exitFullscreen() => setState(() => _fullscreen = false);

  @override
  Widget build(BuildContext context) {
    final appState = widget.appState;
    final terminalHub = widget.terminalHub;
    final sessionId = widget.sessionId;
    final onOpenFiles = widget.onOpenFiles;
    final compact =
        MediaQuery.orientationOf(context) == Orientation.landscape ||
        MediaQuery.viewInsetsOf(context).bottom > 0;
    final listenable = terminalHub ?? appState!;
    return AnimatedBuilder(
      animation: listenable,
      builder: (context, _) {
        final hub = terminalHub;
        final bid = widget.backendId;
        final terminal = hub == null
            ? appState!.terminalForIfKnown(sessionId)
            : hub.terminalForIfKnown(bid!, sessionId);
        final generation = hub == null
            ? appState!.terminalGenerationFor(sessionId)
            : hub.terminalGenerationFor(bid!, sessionId);
        final session = hub == null
            ? appState!.terminalSessionFor(sessionId)
            : hub.sessionFor(bid!, sessionId)?.session;
        final connected =
            (hub == null
                ? appState!.connectionState
                : hub.connectionFor(bid!)) ==
            BackendConnectionState.connected;
        final ready = hub == null
            ? appState!.terminals.canInput(sessionId)
            : hub.canInput(bid!, sessionId);
        final failed = hub == null
            ? appState!.terminals.syncFailed(sessionId)
            : hub.syncFailed(bid!, sessionId);
        final externalName = session?.externalSessionId;
        final canOpenFiles = session?.workspaceRoot != null;
        final fullscreen = _fullscreen && terminal != null;
        return PopScope(
          canPop: !fullscreen,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && fullscreen) _exitFullscreen();
          },
          child: Scaffold(
            appBar: fullscreen
                ? null
                : AppBar(
                    toolbarHeight: compact ? 44 : null,
                    title: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        if (!compact && externalName != null)
                          Text(
                            'zellij attach $externalName',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                  fontFamily: 'monospace',
                                ),
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                    titleSpacing: 0,
                    actions: [
                      if (terminal != null)
                        IconButton(
                          tooltip: 'Select and copy output',
                          icon: const Icon(Icons.copy_outlined),
                          onPressed: () => showCopyOutput(
                            context,
                            terminal.buffer.getText(),
                          ),
                        ),
                      if (terminal != null)
                        IconButton(
                          tooltip: 'Preview web server',
                          icon: const Icon(Icons.language_outlined),
                          onPressed: !connected
                              ? null
                              : () => showWebPreview(
                                  context,
                                  terminal.webLinks,
                                  () => hub == null
                                      ? appState!.terminals.createWebPanel(
                                          sessionId,
                                        )
                                      : hub.createWebPanel(bid!, sessionId),
                                ),
                        ),
                      if (terminal != null)
                        IconButton(
                          icon: const Icon(Icons.fullscreen),
                          tooltip: 'Enter fullscreen',
                          onPressed: () => setState(() => _fullscreen = true),
                        ),
                      if (canOpenFiles)
                        IconButton(
                          icon: const Icon(Icons.folder_open),
                          tooltip: 'Open Files',
                          onPressed: onOpenFiles == null
                              ? null
                              : () async {
                                  await onOpenFiles();
                                  if (context.mounted &&
                                      Navigator.of(context).canPop()) {
                                    Navigator.of(context).pop();
                                  }
                                },
                        ),
                    ],
                  ),
            body: SafeArea(
              top: fullscreen,
              bottom: false,
              child: terminal == null
                  ? const _TerminalEndedView()
                  : TerminalSessionView(
                      key: ValueKey('$sessionId#$generation'),
                      terminal: terminal,
                      pausedReason: ready
                          ? null
                          : !connected
                          ? 'Offline · Input paused'
                          : failed
                          ? 'Sync failed · Reopen to retry'
                          : session?.detached == true
                          ? 'Detached · Reopen to attach'
                          : 'Syncing · Input paused',
                      settingsStore: widget.settingsStore,
                      onExitFullscreen: fullscreen ? _exitFullscreen : null,
                    ),
            ),
          ),
        );
      },
    );
  }
}

class _TerminalEndedView extends StatelessWidget {
  const _TerminalEndedView();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.power_settings_new,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              'Terminal session ended.',
              style: Theme.of(context).textTheme.titleMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: AppSpacing.md),
            OutlinedButton(
              onPressed: () {
                final nav = Navigator.of(context);
                if (nav.canPop()) nav.pop();
              },
              child: const Text('Back to sessions'),
            ),
          ],
        ),
      ),
    );
  }
}

/// xterm.dart TerminalView + the soft-keyboard companion key strip + the
/// gesture host that owns pointer interpretation. Kept outside
/// TerminalDetailScreen so the underlying state (sticky Ctrl flag,
/// output interceptor wiring) survives focus changes that only rebuild
/// the outer Scaffold.
class TerminalSessionView extends StatefulWidget {
  final Terminal terminal;
  final String? pausedReason;
  final SettingsStore? settingsStore;
  final VoidCallback? onExitFullscreen;
  const TerminalSessionView({
    super.key,
    required this.terminal,
    this.pausedReason,
    this.onExitFullscreen,
    this.settingsStore,
  });

  @override
  State<TerminalSessionView> createState() => _TerminalSessionViewState();
}

class _TerminalSessionViewState extends State<TerminalSessionView>
    with WidgetsBindingObserver {
  final TerminalController _ctrl = TerminalController();
  final FocusNode _terminalFocus = FocusNode(debugLabel: 'terminal-session');
  final GlobalKey<TerminalViewState> _terminalViewKey =
      GlobalKey<TerminalViewState>();
  final ScrollController _scrollback = ScrollController();
  final TerminalScrollbackModel _scrollbackModel = TerminalScrollbackModel();

  /// Sticky-modifier state. When armed, the next soft-keyboard character
  /// has Ctrl / Alt applied, then the modifier auto-disarms. Termux-style.
  bool _ctrlArmed = false;
  bool _altArmed = false;

  /// Set while the key bar itself calls `keyInput` with the modifiers
  /// already applied, so [_onOutputProxy] does not apply them twice.
  bool _modifiersApplied = false;

  /// Mirrors the IME's on-screen state so the key bar's keyboard button
  /// can toggle rather than only open.
  bool _keyboardVisible = false;
  double _terminalFontSize = kTerminalFontSizeDefault;
  void Function(String)? _origOnOutput;
  Timer? _fontSaveTimer;

  AnimationStatusListener? _routeAnimListener;
  Animation<double>? _watchedRouteAnim;

  @override
  void initState() {
    super.initState();
    _origOnOutput = widget.terminal.onOutput;
    widget.terminal.onOutput = _onOutputProxy;
    WidgetsBinding.instance.addObserver(this);
    _loadTerminalPrefs();
  }

  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final visible = View.of(context).viewInsets.bottom > 0;
    if (visible != _keyboardVisible) {
      setState(() => _keyboardVisible = visible);
    }
  }

  @override
  void didUpdateWidget(covariant TerminalSessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pausedReason != null && oldWidget.pausedReason == null) {
      _ctrlArmed = _altArmed = false;
      _terminalFocus.unfocus();
    }
    if (oldWidget.settingsStore != widget.settingsStore) {
      _loadTerminalPrefs();
    }
  }

  Future<void> _loadTerminalPrefs() async {
    final store = widget.settingsStore;
    if (store == null) return;
    final prefs = await store.loadTerminalPrefs();
    if (!mounted) return;
    setState(() => _terminalFontSize = prefs.fontSize);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Scaffold consumes the IME inset before it reaches the body.
    _keyboardVisible = View.of(context).viewInsets.bottom > 0;
    // Still needed: even though our RawGestureDetector now wins the arena
    // cleanly, the *first* touch after the route animation also drives
    // soft-keyboard show, and we want the focus already attached when
    // the user starts typing. Without this the first tap-to-focus is
    // observed to drop occasionally on slow devices. Cheap to keep.
    final route = ModalRoute.of(context);
    final anim = route?.animation;
    if (anim == _watchedRouteAnim) return;
    if (_watchedRouteAnim != null && _routeAnimListener != null) {
      _watchedRouteAnim!.removeStatusListener(_routeAnimListener!);
    }
    _watchedRouteAnim = anim;
    if (anim == null) {
      _requestKeyboardAfterTransition();
      return;
    }
    if (anim.status == AnimationStatus.completed) {
      _requestKeyboardAfterTransition();
      return;
    }
    _routeAnimListener = (status) {
      if (status == AnimationStatus.completed) {
        anim.removeStatusListener(_routeAnimListener!);
        _routeAnimListener = null;
        _requestKeyboardAfterTransition();
      }
    };
    anim.addStatusListener(_routeAnimListener!);
  }

  void _requestKeyboardAfterTransition() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _requestTerminalKeyboard();
    });
  }

  void _requestTerminalKeyboard() {
    if (widget.pausedReason != null) return;
    _terminalFocus.requestFocus();
    _terminalViewKey.currentState?.requestKeyboard();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _terminalFocus.requestFocus();
      _terminalViewKey.currentState?.requestKeyboard();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_watchedRouteAnim != null && _routeAnimListener != null) {
      _watchedRouteAnim!.removeStatusListener(_routeAnimListener!);
    }
    if (widget.terminal.onOutput == _onOutputProxy) {
      widget.terminal.onOutput = _origOnOutput;
    }
    _fontSaveTimer?.cancel();
    _scrollback.dispose();
    _scrollbackModel.dispose();
    _terminalFocus.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  /// Intercepts every byte heading to the PTY and applies armed sticky
  /// modifiers to the next typed character.
  ///
  /// onOutput also carries traffic the user did not type: mouse clicks,
  /// wheel events from swipes, and the terminal's own replies to queries
  /// (DA, DSR). All of those are escape sequences, so anything starting
  /// with ESC passes through untouched and leaves the modifier armed.
  void _onOutputProxy(String data) {
    if (widget.pausedReason != null) return;
    final armed = _ctrlArmed || _altArmed;
    if (!armed ||
        _modifiersApplied ||
        data.isEmpty ||
        data.codeUnitAt(0) == 0x1b) {
      _origOnOutput?.call(data);
      return;
    }
    var out = _ctrlArmed ? _ctrlMaybeTransform(data) : data;
    if (_altArmed && data.length == 1) out = '\x1b$out';
    _origOnOutput?.call(out);
    _disarmModifiers();
  }

  void _disarmModifiers() {
    if (!_ctrlArmed && !_altArmed) return;
    if (!mounted) {
      _ctrlArmed = _altArmed = false;
      return;
    }
    setState(() => _ctrlArmed = _altArmed = false);
  }

  String _ctrlMaybeTransform(String data) {
    if (data.length != 1) return data;
    final c = data.codeUnitAt(0);
    if (c >= 0x41 && c <= 0x5a) return String.fromCharCode(c - 0x40);
    if (c >= 0x61 && c <= 0x7a) return String.fromCharCode(c - 0x60);
    if (c >= 0x5b && c <= 0x5f) return String.fromCharCode(c - 0x40);
    if (c == 0x3f) return String.fromCharCode(0x7f);
    return data;
  }

  // Key-bar keys never touch keyboard visibility: a user who hid the IME
  // to read output must be able to page with PgUp / arrows without the
  // keyboard popping back and resizing the PTY.
  void _toggleCtrl() => setState(() => _ctrlArmed = !_ctrlArmed);

  void _toggleAlt() => setState(() => _altArmed = !_altArmed);

  void _sendKey(TerminalKey key, {bool shift = false}) {
    _modifiersApplied = true;
    try {
      widget.terminal.keyInput(
        key,
        shift: shift,
        ctrl: _ctrlArmed,
        alt: _altArmed,
      );
    } finally {
      _modifiersApplied = false;
    }
    _disarmModifiers();
  }

  void _toggleKeyboard() {
    if (_keyboardVisible) {
      _terminalViewKey.currentState?.closeKeyboard();
    } else {
      _requestTerminalKeyboard();
    }
  }

  void _scaleFont(double factor) {
    if (!factor.isFinite || factor <= 0) return;
    final next = clampTerminalFontSize(_terminalFontSize * factor);
    if ((next - _terminalFontSize).abs() < 0.05) return;
    setState(() => _terminalFontSize = next);
    _scheduleSaveTerminalPrefs();
  }

  void _scheduleSaveTerminalPrefs() {
    final store = widget.settingsStore;
    if (store == null) return;
    _fontSaveTimer?.cancel();
    _fontSaveTimer = Timer(const Duration(milliseconds: 250), () {
      unawaited(
        store.saveTerminalPrefs(TerminalPrefs(fontSize: _terminalFontSize)),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final exitButton = widget.onExitFullscreen == null
        ? null
        : IconButton(
            tooltip: 'Exit fullscreen',
            icon: const Icon(Icons.fullscreen_exit),
            onPressed: widget.onExitFullscreen,
          );
    return Column(
      children: [
        Expanded(
          child: TerminalGestureHost(
            terminal: widget.terminal,
            terminalController: _ctrl,
            terminalViewKey: _terminalViewKey,
            scrollback: _scrollbackModel,
            scrollbackController: _scrollback,
            requestKeyboard: _requestTerminalKeyboard,
            onFontScale: _scaleFont,
            child: TerminalView(
              widget.terminal,
              key: _terminalViewKey,
              controller: _ctrl,
              scrollController: _scrollback,
              focusNode: _terminalFocus,
              autofocus: false,
              readOnly: widget.pausedReason != null,
              backgroundOpacity: 1.0,
              // simulateScroll stays off — our host emits the right key
              // / wheel events itself; leaving xterm's simulation
              // enabled would only matter if its inner Scrollable saw
              // pointer input, which it no longer does (host wins arena).
              simulateScroll: false,
              textStyle: TerminalStyle(
                fontSize: _terminalFontSize,
                fontFamily: 'JetBrainsMonoNF',
                fontFamilyFallback: const ['monospace'],
              ),
            ),
          ),
        ),
        if (widget.pausedReason case final message?)
          SafeArea(
            top: false,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              color: Theme.of(context).colorScheme.secondaryContainer,
              child: Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(message, textAlign: TextAlign.center),
                    ),
                  ),
                  ?exitButton,
                ],
              ),
            ),
          )
        else
          TerminalKeyToolbar(
            exitButton: exitButton,
            ctrlArmed: _ctrlArmed,
            altArmed: _altArmed,
            keyboardVisible: _keyboardVisible,
            onCtrl: _toggleCtrl,
            onAlt: _toggleAlt,
            onKey: _sendKey,
            onKeyboard: _toggleKeyboard,
          ),
      ],
    );
  }
}
