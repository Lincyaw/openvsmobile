import 'package:flutter/material.dart';

/// Freeze only the displayed text. The PTY continues to receive output.
Future<void> showCopyOutput(BuildContext context, String text) {
  final snapshot = text.replaceFirst(RegExp(r'\n+$'), '');
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => Scaffold(
        appBar: AppBar(title: const Text('Copy terminal output')),
        body: SafeArea(
          child: snapshot.isEmpty
              ? const Center(child: Text('No output yet'))
              : SelectionArea(
                  child: SingleChildScrollView(
                    reverse: true,
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      snapshot,
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                  ),
                ),
        ),
      ),
    ),
  );
}
