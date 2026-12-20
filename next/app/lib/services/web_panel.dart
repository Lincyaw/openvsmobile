import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

typedef PanelCall = Future<dynamic> Function(String, Map<String, dynamic>);

/// One local browser origin per open panel. The remote destination is always
/// backend loopback. HTTP upgrades and streaming responses use the same
/// ordered RPC connection as other workbench traffic.
class WebPanel {
  WebPanel(this.id, this._call);

  final String? id;
  final PanelCall _call;
  final _sockets = <String, Socket>{};
  final _versions = <String, int>{};
  ServerSocket? _listener;
  String? _instance;
  bool _closed = false;
  int _next = 0;
  int? _port;
  bool _https = false;
  int _epoch = 0;
  void Function()? onClose;
  final _random = Random.secure();

  Future<Uri> open(Uri target) async {
    _port = target.port;
    _https = target.scheme == 'https';
    await reconnect();
    // Separate hostnames keep cookies from leaking between local web apps.
    final ip = InternetAddress(
      '127.${1 + _random.nextInt(254)}.${_random.nextInt(256)}.${1 + _random.nextInt(254)}',
    );
    final server = await ServerSocket.bind(ip, 0);
    if (_closed) {
      await server.close();
      throw StateError('Panel closed');
    }
    _listener = server;
    final origin = Uri(scheme: 'http', host: ip.address, port: server.port);
    final uri = target.replace(
      scheme: 'http',
      host: ip.address,
      port: server.port,
    );
    if (uri.origin != origin.origin) {
      close();
      throw StateError('Invalid panel origin');
    }
    server.listen(_accept, onError: (Object _) => close());
    return uri;
  }

  void disconnected() {
    _epoch++;
    _instance = null;
    for (final stream in _sockets.keys.toList()) {
      _remove(stream);
    }
  }

  Future<void> reconnect() async {
    if (_closed || _port == null) return;
    final epoch = ++_epoch;
    final result = await _call('terminal.web.open', {
      'sessionId': ?id,
      'port': _port,
      'https': _https,
    });
    final instance = result['instance'] as String;
    if (_closed || epoch != _epoch) {
      unawaited(
        _call('terminal.web.dispose', {
          'instance': instance,
        }).then<void>((_) {}, onError: (Object _) {}),
      );
      return;
    }
    _instance = instance;
  }

  Future<dynamic> _send(String method, String stream, [String? data]) => _call(
    'terminal.web.$method',
    {'instance': _instance, 'stream': stream, 'data': ?data},
  );

  Future<void> _accept(Socket socket) async {
    if (_closed || _instance == null || _sockets.length >= 16) {
      socket.destroy();
      return;
    }
    final stream = '${_listener!.port}-${_next++}';
    _sockets[stream] = socket;
    _versions[stream] = 0;
    unawaited(socket.done.catchError((Object _) {}));
    try {
      var first = true;
      final prefix = BytesBuilder();
      await for (final chunk in socket) {
        var bytes = chunk;
        if (first) {
          prefix.add(chunk);
          if (prefix.length < 12) continue;
          bytes = prefix.takeBytes();
        }
        for (var offset = 0; offset < bytes.length; offset += 65536) {
          if (!_sockets.containsKey(stream)) return;
          await _send(
            first ? 'connect' : 'write',
            stream,
            base64Encode(
              bytes.sublist(offset, min(offset + 65536, bytes.length)),
            ),
          );
          first = false;
        }
      }
    } catch (_) {
      // Browser cancellation and transport disconnect both end the stream.
    } finally {
      _remove(stream);
    }
  }

  void onPush(String method, Map<String, dynamic> p) {
    if (_closed || p['instance'] != _instance) return;
    final stream = p['stream'];
    if (stream is! String) return;
    final socket = _sockets[stream];
    if (socket == null) return;
    final expected = _versions[stream]! + 1;
    if (p['version'] != expected) {
      _remove(stream);
      return;
    }
    _versions[stream] = expected;
    if (method == 'terminal.web.closed') {
      _sockets.remove(stream);
      _versions.remove(stream);
      unawaited(_finish(socket));
      return;
    }
    try {
      socket.add(base64Decode(p['data'] as String));
    } catch (_) {
      _remove(stream);
    }
  }

  Future<void> _finish(Socket socket) async {
    try {
      await socket.flush();
      await socket.close();
    } catch (_) {
      socket.destroy();
    }
  }

  void _remove(String stream) {
    final socket = _sockets.remove(stream);
    if (socket == null) return;
    _versions.remove(stream);
    socket.destroy();
    if (!_closed && _instance != null) {
      unawaited(
        _send('close', stream).then<void>((_) {}, onError: (Object _) {}),
      );
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    onClose?.call();
    if (_instance != null) {
      unawaited(
        _send('dispose', '').then<void>((_) {}, onError: (Object _) {}),
      );
    }
    _listener?.close();
    for (final stream in _sockets.keys.toList()) {
      _remove(stream);
    }
  }
}

/// URLs come from rendered terminal text, including rejoined wrapped lines.
/// Keep the private query in memory only. Render the host and port in the picker.
List<Uri> terminalWebLinks(String text) {
  final links = <int, Uri>{};
  final matches = RegExp(
    r'''\b(?:https?://)?(?:localhost|127\.0\.0\.1|0\.0\.0\.0):[0-9]{1,5}\b(?:[/?#][^\s<>"']*)?''',
    caseSensitive: false,
  ).allMatches(text);
  for (final m in matches) {
    if (m.start > 0 && '/.@'.contains(text[m.start - 1])) continue;
    final raw = m[0]!;
    final uri = Uri.tryParse(raw.contains('://') ? raw : 'http://$raw');
    if (uri == null || uri.port < 1 || uri.port > 65535) continue;
    links.remove(uri.port);
    links[uri.port] = uri;
  }
  return links.values.toList().reversed.take(8).toList();
}
