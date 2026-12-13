import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../../ui/app_tokens.dart';

const double _kKeyRowHeight = 40;
const double _kDpadCell = 40;

class TerminalKeyToolbar extends StatelessWidget {
  final bool ctrlArmed;
  final bool altArmed;
  final bool keyboardVisible;
  final VoidCallback onCtrl;
  final VoidCallback onAlt;
  final void Function(TerminalKey key, {bool shift}) onKey;
  final VoidCallback onKeyboard;
  final Widget? exitButton;
  const TerminalKeyToolbar({
    super.key,
    this.exitButton,
    required this.ctrlArmed,
    required this.altArmed,
    required this.keyboardVisible,
    required this.onCtrl,
    required this.onAlt,
    required this.onKey,
    required this.onKeyboard,
  });

  Widget _arrow(String label, String semantic, TerminalKey key) => SizedBox(
    width: _kDpadCell,
    child: _KeyBtn(
      label: label,
      semanticLabel: semantic,
      repeat: true,
      onTap: () => onKey(key),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final keyboard = SizedBox(
      width: _kDpadCell,
      child: _KeyBtn(
        key: const ValueKey('terminal-keyboard-toggle'),
        icon: keyboardVisible ? Icons.keyboard_hide : Icons.keyboard,
        semanticLabel: keyboardVisible ? 'Hide keyboard' : 'Show keyboard',
        onTap: onKeyboard,
      ),
    );
    final up = _arrow('↑', 'Up', TerminalKey.arrowUp);
    final left = _arrow('←', 'Left', TerminalKey.arrowLeft);
    final down = _arrow('↓', 'Down', TerminalKey.arrowDown);
    final right = _arrow('→', 'Right', TerminalKey.arrowRight);
    final arrows = [left, down, up, right];
    final primary = [
      _KeyBtn(label: 'Esc', onTap: () => onKey(TerminalKey.escape)),
      _KeyBtn(label: 'Ctrl', onTap: onCtrl, highlighted: ctrlArmed),
      _KeyBtn(label: 'Tab', onTap: () => onKey(TerminalKey.tab)),
    ];
    final secondary = [
      _KeyBtn(label: 'Alt', onTap: onAlt, highlighted: altArmed),
      _KeyBtn(
        label: '⇧Tab',
        semanticLabel: 'Shift Tab',
        onTap: () => onKey(TerminalKey.tab, shift: true),
      ),
    ];
    final navigation = [
      _KeyBtn(label: 'Home', onTap: () => onKey(TerminalKey.home)),
      _KeyBtn(label: 'End', onTap: () => onKey(TerminalKey.end)),
      _KeyBtn(
        label: 'PgUp',
        repeat: true,
        onTap: () => onKey(TerminalKey.pageUp),
      ),
      _KeyBtn(
        label: 'PgDn',
        repeat: true,
        onTap: () => onKey(TerminalKey.pageDown),
      ),
      _KeyBtn(
        label: 'Del',
        repeat: true,
        onTap: () => onKey(TerminalKey.delete),
      ),
    ];
    return Material(
      elevation: 2,
      child: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Reserve space for ten labels, five controls and fullscreen exit.
            final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
            final wide =
                constraints.maxWidth >= 720 * scale.clamp(1.0, double.infinity);
            final exit = SizedBox(width: _kDpadCell, child: exitButton);
            if (wide || keyboardVisible) {
              // Keep dismissal controls pinned. On phones put the arrows
              // immediately after Esc/Ctrl/Tab in the scrollable strip.
              return _KeyRow(
                fixed: true,
                children: [
                  Expanded(
                    child: wide
                        ? _KeyRow(
                            spread: true,
                            children: [...primary, ...secondary, ...navigation],
                          )
                        : _KeyRow(
                            children: [
                              ...primary,
                              ...arrows,
                              ...secondary,
                              ...navigation,
                            ],
                          ),
                  ),
                  if (wide) ...arrows,
                  keyboard,
                  if (exitButton != null) exit,
                ],
              );
            }
            return Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _KeyRow(children: [...primary, ...secondary]),
                      _KeyRow(children: navigation),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: AppSpacing.xs),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _KeyRow(fixed: true, children: [keyboard, up, exit]),
                      _KeyRow(fixed: true, children: [left, down, right]),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Keep each row at the same height when switching layouts.
class _KeyRow extends StatelessWidget {
  final List<Widget> children;
  final bool spread;
  final bool fixed;
  const _KeyRow({
    required this.children,
    this.spread = false,
    this.fixed = false,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: _kKeyRowHeight,
      child: fixed
          ? Row(mainAxisSize: MainAxisSize.min, children: children)
          : spread
          ? Row(children: [for (final key in children) Expanded(child: key)])
          : ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              children: children,
            ),
    );
  }
}

/// A key-bar button. With [repeat], holding it fires [onTap] repeatedly
/// after a short delay, like a hardware key.
class _KeyBtn extends StatefulWidget {
  final String? label;
  final IconData? icon;
  final String? semanticLabel;
  final VoidCallback onTap;
  final bool highlighted;
  final bool repeat;
  const _KeyBtn({
    super.key,
    this.label,
    this.icon,
    this.semanticLabel,
    required this.onTap,
    this.highlighted = false,
    this.repeat = false,
  }) : assert(label != null || icon != null);

  @override
  State<_KeyBtn> createState() => _KeyBtnState();
}

class _KeyBtnState extends State<_KeyBtn> {
  static const _repeatDelay = Duration(milliseconds: 350);
  static const _repeatInterval = Duration(milliseconds: 60);

  Timer? _repeatTimer;

  void _handleTap() {
    HapticFeedback.selectionClick();
    widget.onTap();
  }

  void _startRepeat() {
    _handleTap();
    _repeatTimer?.cancel();
    _repeatTimer = Timer.periodic(_repeatInterval, (_) => widget.onTap());
  }

  void _stopRepeat() {
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  @override
  void dispose() {
    _stopRepeat();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const padding = EdgeInsets.symmetric(horizontal: 6);
    const minSize = Size(44, 48);
    const density = VisualDensity.compact;
    final Widget content = widget.icon != null
        ? Icon(widget.icon, size: 18)
        : FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              widget.label!,
              maxLines: 1,
              style: Theme.of(context).textTheme.labelMedium,
            ),
          );
    Widget button = widget.highlighted
        ? FilledButton(
            onPressed: _handleTap,
            style: FilledButton.styleFrom(
              padding: padding,
              visualDensity: density,
              minimumSize: minSize,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: content,
          )
        : OutlinedButton(
            onPressed: _handleTap,
            style: OutlinedButton.styleFrom(
              padding: padding,
              visualDensity: density,
              minimumSize: minSize,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: content,
          );
    if (widget.repeat) {
      // A long-press recognizer beside the button's tap recognizer: a
      // quick tap still wins as a single press, holding past the delay
      // switches to auto-repeat until the finger lifts.
      button = RawGestureDetector(
        gestures: <Type, GestureRecognizerFactory>{
          LongPressGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(duration: _repeatDelay),
                (r) {
                  r.onLongPressStart = (_) => _startRepeat();
                  r.onLongPressEnd = (_) => _stopRepeat();
                  r.onLongPressCancel = _stopRepeat;
                },
              ),
        },
        child: button,
      );
    }
    if (widget.semanticLabel != null) {
      button = Semantics(
        label: widget.semanticLabel,
        excludeSemantics: true,
        button: true,
        child: button,
      );
    }
    return Focus(
      canRequestFocus: false,
      descendantsAreFocusable: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: button,
      ),
    );
  }
}
