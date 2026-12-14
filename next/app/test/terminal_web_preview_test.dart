import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobilecode/screens/terminal/web_preview.dart';
import 'package:mobilecode/services/terminal_links.dart';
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
  test('OSC 8 restores hard-wrapped links across PTY chunks', () {
    final terminal = Terminal()..trackWebLinks();
    const url = 'http://127.0.0.1:41761/?token=example;123#chat';
    terminal.write('\x1b]8;id=4;http://127.');
    terminal.write('0.0.1:41761/?token=example;123#chat\x1b\\');
    terminal.write(
      'http://127.0.0.1:41761/?token=ex\r\nample;12\r\n3#chat\x1b]8;;\x1b\\',
    );
    expect(
      terminalWebLinks(terminal.buffer.getText()).single.toString(),
      isNot(url),
    );
    expect(terminal.webLinks.single.toString(), url);
    terminal.write('\r\nhttp://127.0.0.1:41761/\r\n');
    expect(terminal.webLinks.single.hasQuery, isFalse);
  });

  test('a hard break inside the port does not create a second server', () {
    final t = Terminal()..trackWebLinks();
    t.write(
      '\x1b]8;;https://localhost:3000/start\x07'
      'https://localhost:30\r\n00/start\x1b]8;;\x07',
    );
    expect(t.webLinks.single.toString(), 'https://localhost:3000/start');
  });

  test('hidden and mismatched links do not override visible output', () {
    final t = Terminal()..trackWebLinks();
    t.write('\x1b]8;;https://localhost:3000/?old\x07label\x1b]8;;\x07');
    expect(t.webLinks, isEmpty);
    t.write('\r\nhttps://localhost:3000/?o\r\nther');
    expect(t.webLinks.single.query, 'o');
  });

  testWidgets('picker hides private query and validates port', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showWebPreview(context, [
                Uri.parse('http://localhost:5173/?token=private'),
              ], () => null),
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
    expect(find.textContaining('Open full link'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), '70000');
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Enter 1–65535'), findsOneWidget);
  });
}
