import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobilecode/backend_client.dart';
import 'package:mobilecode/settings_store.dart';
import 'package:mobilecode/state/terminals_notifier.dart';
import 'package:mobilecode/state/terminal_hub.dart';

class _Client extends BackendClient {
  final writes = <String>[];
  final calls = <Map<String, dynamic>>[];
  final subscriptions = <Map<String, dynamic>>[];
  Future<Map<String, dynamic>> Function()? history;

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? params]) async {
    switch (method) {
      case 'terminal.list':
        return {
          'sessions': [
            for (final id in ['a', 'b'])
              {'id': id, 'cols': 80, 'rows': 24, 'cwd': '/', 'createdAt': 1},
          ],
          'previews': [
            {'sessionId': 'b', 'detached': true},
            {'sessionId': 'a', 'dataBase64': 'YQ==', 'lastDataAt': 42},
          ],
        };
      case 'terminal.subscribe':
        subscriptions.add(params!);
      case 'terminal.history':
        calls.add(params!);
        return history!();
      case 'terminal.write':
        writes.add(utf8.decode(base64Decode(params!['dataBase64'])));
    }
    return {};
  }
}

Map<String, dynamic> _history(
  String text,
  int end, {
  String mode = 'snapshot',
  String stream = 's',
}) => {
  'mode': mode,
  'streamId': stream,
  'scrollbackOffsetEnd': end,
  'scrollbackBase64': base64Encode(utf8.encode(text)),
};

void main() {
  late _Client client;
  late TerminalsNotifier model;
  void data(List<int> bytes, int end, {String stream = 's'}) {
    model.onTerminalData({
      'sessionId': 'a',
      'seqEnd': end,
      'streamId': stream,
      'dataBase64': base64Encode(bytes),
    });
  }

  setUp(() {
    client = _Client();
    client.state.value = BackendConnectionState.connected;
    model = TerminalsNotifier(client: client, reportError: (_) {});
  });
  tearDown(() async {
    model.dispose();
    await client.dispose();
  });

  test('decodes UTF-8 across frames and resets the watermark on reattach', () {
    final t = model.terminalFor('a');
    final bytes = utf8.encode('中');
    data(bytes.sublist(0, 1), 1);
    data(bytes.sublist(1), 3);
    expect(t.buffer.getText().trim(), '中');
    model.onTerminalDetached({'sessionId': 'a'});
    data([65], 1, stream: 'next');
    expect(t.buffer.getText().trim(), '中A');
  });

  test('failed history keeps the screen and blocks writes', () async {
    final t = model.terminalFor('a');
    data([65], 1);
    client.history = () async => throw BackendRpcException(-1, 'dropped');
    await model.replayHistory('a');
    expect(model.terminalFor('a'), same(t));
    expect(t.buffer.getText().trim(), 'A');
    t.onOutput!('x');
    expect(client.writes, isEmpty);
  });

  test(
    'incremental replay merges racing output once and preserves the terminal',
    () async {
      client.history = () async => _history('AB', 2);
      await model.replayHistory('a');
      final t = model.terminalFor('a');
      final pending = Completer<Map<String, dynamic>>();
      client.history = () => pending.future;
      final replay = model.replayHistory('a');
      expect(client.calls.last, containsPair('sinceSeq', 2));
      data([67, 68], 4);
      pending.complete(_history('C', 3, mode: 'replay'));
      await replay;
      expect(model.terminalFor('a'), same(t));
      expect(t.buffer.getText().trim(), 'ABCD');
      t.onOutput!('\x1b[A');
      t.onOutput!('\x1b[A');
      t.onOutput!('x');
      expect(client.writes, ['\x1b[A\x1b[A', 'x']);
      client.state.value = BackendConnectionState.reconnecting;
      t.onOutput!('z');
      expect(client.writes.length, 2);
    },
  );

  test(
    'list uses passive previews and history is fetched only on focus',
    () async {
      await model.refresh();
      expect(client.calls, isEmpty);
      expect(model.sessionFor('b')!.detached, isTrue);
      expect(model.previewFor('a').lastDataAt, 42);
      expect(client.subscriptions.last['previewIds'], ['a', 'b']);
      client.history = () async => _history('A', 1);
      model.focusTerminal('a');
      await Future<void>.delayed(Duration.zero);
      expect(client.calls.single['sessionId'], 'a');
      expect(client.subscriptions.last['previewIds'], ['b']);
      model.releaseTerminal('a');
      expect(client.subscriptions.last['previewIds'], ['a', 'b']);
    },
  );

  test('Iroh history negotiates gzip and renders decompressed bytes', () async {
    client.configure(
      host: '',
      port: 0,
      token: '',
      transport: BackendTransport.iroh,
    );
    client.history = () async => {
      ..._history('', 3),
      'encoding': 'gzip',
      'scrollbackBase64': base64Encode(gzip.encode(utf8.encode('中'))),
    };
    await model.replayHistory('a');
    expect(client.calls.single['acceptEncoding'], 'gzip');
    expect(model.terminalFor('a').buffer.getText().trim(), '中');
  });
  test(
    'the active hub borrows the primary client and never disposes it',
    () async {
      final hub = TerminalHub(
        clientFactory: () => throw StateError('duplicate connection'),
      );
      const target = BackendTarget(
        id: 'server',
        name: 'server',
        host: 'localhost',
        port: 9999,
        token: 'test',
        origin: BackendOrigin.manual,
        addedAt: 1,
      );
      hub.updateBackends(
        [target],
        activeBackendId: target.id,
        activeClient: client,
        activeTerminals: model,
      );
      await model.refresh();
      expect(hub.sessionsForBackend(target.id), hasLength(2));
      hub.dispose();
      expect(client.isConnected, isTrue);
      await model.refresh();
      expect(model.currentTerminals, hasLength(2));
    },
  );

  test('late history cannot restore a disconnected session', () async {
    final t = model.terminalFor('a');
    data([65], 1);
    final pending = Completer<Map<String, dynamic>>();
    client.history = () => pending.future;
    final replay = model.replayHistory('a');
    client.state.value = BackendConnectionState.reconnecting;
    pending.complete(_history('old', 3));
    await replay;
    expect(model.terminalFor('a'), same(t));
    expect(model.canInput('a'), isFalse);
  });
  test(
    'backgrounding a terminal suspends input until missing output is replayed',
    () async {
      await model.refresh();
      client.history = () async => _history('A', 1);
      model.focusTerminal('a');
      await Future<void>.delayed(Duration.zero);
      final t = model.terminalFor('a');
      model.setBackground(true);
      expect(model.canInput('a'), isFalse);
      expect(client.subscriptions.last['previewIds'], ['a', 'b']);
      client.history = () async => _history('B', 2, mode: 'replay');
      model.setBackground(false);
      expect(model.canInput('a'), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(model.canInput('a'), isTrue);
      expect(t.buffer.getText().trim(), 'AB');
    },
  );
}
