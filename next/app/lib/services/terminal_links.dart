import 'package:xterm/xterm.dart';

import 'web_panel.dart';

/// Keep link hints with the xterm that received them, including during replay.
/// Replacing the terminal on reconnect also drops its old targets.
extension TerminalLinks on Terminal {
  static final _targets = Expando<Map<int, String>>();

  void trackWebLinks() {
    final targets = _targets[this] = <int, String>{};
    onPrivateOSC = (code, args) {
      if (code != '8' || args.length < 2) return;
      // OSC 8 ; params ; URI ST. xterm splits on every semicolon.
      final raw = args.skip(1).join(';');
      if (raw.isEmpty || raw.length > 4096) return;
      final uri = Uri.tryParse(raw);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          !const {'localhost', '127.0.0.1', '0.0.0.0'}.contains(uri.host) ||
          uri.userInfo.isNotEmpty ||
          uri.port < 1 ||
          uri.port > 65535) {
        return;
      }
      targets.remove(uri.port);
      targets[uri.port] = raw;
      if (targets.length > 8) targets.remove(targets.keys.first);
    };
  }

  List<Uri> get webLinks {
    final text = buffer.getText();
    final targets = _targets[this];
    if (targets == null || targets.isEmpty) return terminalWebLinks(text);

    // A multiplexer can redraw a URL as hard lines, even mid-port. Remove
    // only breaks proven by an exact match with a visible OSC 8 target.
    final result = StringBuffer();
    var cursor = 0;
    for (final match in RegExp(
      r'https?://',
      caseSensitive: false,
    ).allMatches(text)) {
      if (match.start < cursor) continue;
      for (final full in targets.values) {
        var i = match.start;
        var j = 0;
        while (i < text.length && j < full.length) {
          if (text[i] == '\n') {
            i++;
            continue;
          }
          if (text[i] != full[j]) break;
          i++;
          j++;
        }
        if (j != full.length || i == match.start + j) continue;
        result.write(text.substring(cursor, match.start));
        result.write(full);
        cursor = i;
        break;
      }
    }
    if (cursor == 0) return terminalWebLinks(text);
    result.write(text.substring(cursor));
    return terminalWebLinks(result.toString());
  }
}
