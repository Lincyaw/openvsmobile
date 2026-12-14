import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobilecode/screens/terminal/web_preview.dart';
import 'package:mobilecode/services/web_panel.dart';
import 'package:xterm/xterm.dart';

void main() {
  test('wrapped terminal links retain the launch path, query and hash', () {
    final terminal = Terminal()..resize(20, 10);
    const url = 'http://127.0.0.1:3080/?token=example123#chat';
    terminal.write('dsh web: $url\r\n');
    expect(terminalWebLinks(terminal.buffer.getText()).single.toString(), url);
  });
  test('recent loopback HTTP links are deduplicated and scoped', () {
    final links = terminalWebLinks(
      'localhost:5173 http://0.0.0.0:3000/ http://localhost:5173/app https://localhost:8443 example.localhost:4000 localhost:65536',
    );
    expect(links.map((e) => e.port), [8443, 5173, 3000]);
    expect(links.first.scheme, 'https');
    expect(links[1].path, '/app');
  });
  testWidgets('picker hides private query and validates port', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showWebPreview(
                context,
                'http://localhost:5173/?token=private',
                () => null,
              ),
              child: const Text('Preview'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    expect(find.text('http://localhost:5173'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await tester.enterText(find.byType(TextFormField), '70000');
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Enter 1–65535'), findsOneWidget);
  });
}
