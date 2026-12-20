// PTY-side state: the backend-global session list, the focused session,
// live xterm.dart Terminal objects, and the seqEnd / backlog
// machinery that keeps history-replay vs. live-stream watertight on
// reconnect. Composed as a child of AppState (see docs/conventions.md §2 —
// "If `AppState` outgrows one file, split it into composed sub-notifiers").
//
// Why it lives apart:
//   * AppState was ~800 lines once file-tree + picker + bootstrap state
//     piled on; reviewers asked for a clean seam.
//   * This class is the natural cleavage: every method touches sessionId-
//     keyed Maps and nothing about workspaces / files / picker / settings.
//   * AppState owns one instance, listens to it, and re-broadcasts its
//     changes via `notifyListeners`. The widget-facing surface stays
//     "subscribe to AppState"; this child is invisible to screens.
//
// Session persistence (docs/design/mobile-code-platform.md §5.1): backend
// The visible terminal follows a byte stream. Other sessions receive
// bounded replacement previews. Reconnect restores missing bytes when
// possible and preserves the last rendered screen while synchronization runs.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip;

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import '../backend_client.dart';
import '../models.dart';
import '../services/diag_log.dart';
import '../services/terminal_links.dart';
import '../services/web_panel.dart';
import '../services/terminal_diag.dart';

/// Keep `terminal.history` responses under the 1 MiB Iroh text-frame cap after
/// base64 and JSON overhead. The backend scrollback buffer defaults to 1 MiB,
/// which expands past that cap if requested whole.
const int kTerminalHistoryReplayMaxBytes = 512 * 1024;

/// Reports a user-facing operation error upward. AppState surfaces it via
/// SnackBar in the standard way.
typedef ReportOperationError = void Function(String message);

class TerminalsNotifier extends ChangeNotifier {
  final BackendClient _client;
  final ReportOperationError _reportError;

  TerminalsNotifier({
    required BackendClient client,
    required ReportOperationError reportError,
  }) : this._(client, reportError);

  TerminalsNotifier._(this._client, this._reportError) {
    _client.state.addListener(_onConnection);
  }

  final _streams = <String, String>{};
  final _decoders = <String, ByteConversionSink>{};
  final _syncs = <String, Object>{};
  final _ready = <String>{};
  final _failed = <String>{};
  bool syncFailed(String id) => _failed.contains(id);
  final _viewing = <String>{};
  final _sizes = <String, (int, int)>{};
  final _previewCache = <String, TerminalPreview>{};
  bool _previews = false;
  bool _background = false;
  Timer? _previewTimer;

  void setBackground(bool value) {
    if (value == _background) return;
    _background = value;
    _client.setActivity(background: value);
    if (!_previews || _viewing.isEmpty || !_client.isConnected) return;
    refreshTerminalSubscription();
    for (final id in _viewing) {
      if (value) {
        _pause(id);
      } else if (sessionFor(id)?.detached == false) {
        unawaited(replayHistory(id));
      }
    }
    notifyListeners();
  }

  void _pause(String id) {
    _ready.remove(id);
    _syncs.remove(id);
    _backlog.remove(id);
    _backlogBytes.remove(id);
    _previewCache.remove(id);
  }

  bool _disposed = false;
  int _refreshId = 0;

  bool canInput(String id) =>
      _client.isConnected && _ready.contains(id) && !_syncs.containsKey(id);

  void _onConnectionReset() {
    _web?.close();
    _previewTimer?.cancel();
    _previewTimer = null;
    _refreshId++;
    _syncs.clear();
    _ready.clear();
    _failed.clear();
    _viewing.clear();
    _client.setActivity(interactive: false);
  }

  WebPanel? _web;

  WebPanel createWebPanel([String? sessionId]) {
    _web?.close();
    final panel = WebPanel(sessionId, _client.call);
    _web = panel;
    final sub = _client.notifications.listen((event) {
      if (event.method == 'terminal.web.data' ||
          event.method == 'terminal.web.closed') {
        panel.onPush(event.method, event.params as Map<String, dynamic>);
      }
    });
    panel.onClose = () {
      unawaited(sub.cancel());
      if (identical(_web, panel)) _web = null;
    };
    return panel;
  }

  void _onConnection() {
    if (_client.isConnected) {
      unawaited(
        _web?.reconnect().catchError((Object _) {
          _reportError('Could not reconnect the web preview.');
        }),
      );
      return;
    }
    _web?.disconnected();
    _refreshId++;
    _ready.clear();
    _failed.clear();
    _syncs.clear();
    _backlog.clear();
    _backlogBytes.clear();
  }

  Future<void> refresh() async {
    final request = ++_refreshId;
    Map<String, dynamic> result;
    try {
      result =
          await _client.call('terminal.list', {
                'includePreviews': true,
                'subscribePreviews': true,
              })
              as Map<String, dynamic>;
    } catch (_) {
      if (request == _refreshId && !_disposed) {
        _failed.addAll(_viewing.where((id) => !_ready.contains(id)));
        notifyListeners();
      }
      rethrow;
    }
    if (request != _refreshId || _disposed) return;
    final previews = result['previews'] as List?;
    _previews = previews != null;
    final detached = <String>{};
    for (final preview in previews ?? const []) {
      if (preview is! Map<String, dynamic>) continue;
      if (preview['detached'] == true) {
        detached.add(preview['sessionId'] as String);
      }
      onPreview(preview);
    }
    final sessions = (result['sessions'] as List)
        .cast<Map<String, dynamic>>()
        .map(TerminalSession.fromJson)
        .map((s) => detached.contains(s.id) ? s.copyWith(detached: true) : s)
        .toList();
    setSessions(sessions);
    final ids = sessions.map((s) => s.id).toSet();
    final targets = _viewing.where(ids.contains).toList();
    if (!_previews) targets.addAll(ids.difference(_viewing));
    for (final id in targets) {
      if (request != _refreshId || _disposed) return;
      if (_previews &&
          (_background || !_viewing.contains(id) || detached.contains(id))) {
        _pause(id);
        continue;
      }
      await replayHistory(id);
    }
  }

  void onPreview(Map<String, dynamic> p) {
    final id = p['sessionId'] as String;
    final data = p['dataBase64'] as String?;
    if (data == null) return;
    _previewBuffer[id] = base64Decode(data);
    final time = (p['lastDataAt'] as num?)?.toInt();
    if (time != null) _previewLastDataAt[id] = time;
    _previewCache.remove(id);
    _clearDetachedIfSet(id);
    previewVersion.value++;
  }

  void releaseTerminal(String id) {
    if (!_viewing.remove(id)) return;
    _client.setActivity(interactive: _viewing.isNotEmpty);
    if (_previews) {
      _pause(id);
      if (_client.isConnected) refreshTerminalSubscription();
    }
  }

  /// List updates are independent of real-time writes to the visible xterm.
  final ValueNotifier<int> previewVersion = ValueNotifier<int>(0);

  // Backend-global terminal session list (mirror of `terminal.list`).
  final List<TerminalSession> _sessions = [];

  // Focused session id. Terminal focus is no longer workspace-scoped because
  // sessions are backend-global and only carry an optional workspace link.
  String? _focusedTerminalId;

  // Retain the last rendered screen and UTF-8 decoder for incremental resume.
  final Map<String, Terminal> _xterms = {};

  // Monotonic generation per sessionId. Bumped whenever the Terminal in
  // `_xterms` is replaced (e.g. after a reconnect history replay). The
  // terminal_tab widget composes its ValueKey from sessionId + generation
  // so the TerminalView rebuilds when the underlying Terminal swaps.
  final Map<String, int> _xtermGen = {};

  // Last seqEnd actually written into the xterm for a session. Used to drop
  // duplicate chunks that arrive after `terminal.history` (which captures
  // bytes up to scrollbackOffsetEnd; any live chunk with seqEnd <= that has
  // already been rendered as part of the replay).
  final Map<String, int> _lastWrittenSeq = {};

  // Pending chunks per session that arrived before the Terminal was created.
  // Each entry is (bytes, seqEnd) so we can dedupe against history offsets
  // on flush. Capped to ~256 KB per session by total byte count.
  static const int _backlogCap = 256 * 1024;
  final Map<String, List<_BacklogChunk>> _backlog = {};
  final Map<String, int> _backlogBytes = {};

  // Per-session preview ring buffer. Holds the last ~512 bytes of raw output
  // so the session-list "last message" preview can ANSI-strip and pick the
  // tail line. The xterm Terminal owns its own scrollback; this buffer feeds
  // ONLY the list-view preview (issue #63 implementation note: "keep a small
  // ring buffer ... sample the tail").
  static const int _previewBufferCap = 512;
  final Map<String, Uint8List> _previewBuffer = {};
  final Map<String, int> _previewLastDataAt = {};

  // Per-session resize debounce timers. Keyboard show/hide on mobile fires
  // rapid consecutive resize events; coalescing into one RPC after 200ms
  // prevents a SIGWINCH storm in multiplexer-backed sessions (zellij relays
  // every resize to the running program, causing full TUI redraws).
  final Map<String, Timer> _resizeTimers = {};

  // ---- Getters ----

  /// Terminal sessions known on the active backend. The name is preserved
  /// for the existing widget-facing AppState API; it is no longer scoped to
  /// the current workspace.
  List<TerminalSession> get currentTerminals => List.unmodifiable(_sessions);

  String? get focusedTerminalId => _focusedTerminalId;

  TerminalSession? sessionFor(String sessionId) {
    for (final session in _sessions) {
      if (session.id == sessionId) return session;
    }
    return null;
  }

  /// Generation counter for a session's underlying Terminal. The UI uses
  /// this in its ValueKey so the TerminalView force-rebuilds when we swap
  /// the Terminal (e.g. after a reconnect history replay).
  int terminalGenerationFor(String sessionId) => _xtermGen[sessionId] ?? 0;

  Terminal terminalFor(String sessionId) {
    final existing = _xterms[sessionId];
    if (existing != null) return existing;
    final t = _buildTerminal(sessionId);
    _xterms[sessionId] = t;
    if (!_syncs.containsKey(sessionId) && !_viewing.contains(sessionId)) {
      _flushBacklog(sessionId, t);
    }
    _restoreAltBufferIfNeeded(sessionId, t);
    DiagLog.instance.log(
      DiagCat.info,
      'terminalFor($sessionId) created → alt=${t.isUsingAltBuffer}',
    );
    return t;
  }

  Terminal? terminalForIfKnown(String sessionId) {
    if (sessionFor(sessionId) == null) return null;
    return terminalFor(sessionId);
  }

  /// Last-line preview for [sessionId]'s session-list row. Returns null when
  /// the session has produced no output yet. The widget formats `text`
  /// (already ANSI-stripped and truncated) and `lastDataAt` (epoch ms,
  /// last byte arrival) for display. `recentText` is non-display context
  /// for lightweight status detection such as agent approval prompts.
  TerminalPreview previewFor(String sessionId) =>
      _previewCache.putIfAbsent(sessionId, () => _readPreview(sessionId));

  TerminalPreview _readPreview(String sessionId) {
    final ts = _previewLastDataAt[sessionId];
    // Prefer the live xterm screen buffer when we have one — full-screen
    // TUIs like zellij / tmux / claude repaint their entire viewport on
    // every frame, so the raw byte stream is just a slurry of cursor
    // positioning + status-bar chrome. The interpreted buffer holds the
    // actual rendered cells, which is what the user sees.
    final term = _previews && (_background || !_viewing.contains(sessionId))
        ? null
        : _xterms[sessionId];
    if (term != null) {
      final fromBuffer = extractPreviewFromTerminal(term);
      if (fromBuffer != null) {
        return TerminalPreview(
          text: fromBuffer,
          lastDataAt: ts,
          recentText: extractRecentTextFromTerminal(term),
        );
      }
    }
    // Fallback for sessions that haven't materialised a Terminal yet
    // (e.g. preview row visible before the user has focused the
    // session). Byte-stream stripping is best-effort.
    final buffer = _previewBuffer[sessionId];
    final text = buffer == null ? null : extractPreviewLine(buffer);
    return TerminalPreview(
      text: text,
      lastDataAt: ts,
      recentText: buffer == null ? null : extractRecentText(buffer),
    );
  }

  // ---- Snapshot installation (called from AppState.refreshWorkspaces) ----

  /// Replace the cached backend-global session list. Used after a successful
  /// `terminal.list` RPC. Only visible sessions need a complete screen.
  void setSessions(List<TerminalSession> sessions) {
    final ids = sessions.map((s) => s.id).toSet();
    for (final old in _sessions) {
      if (!ids.contains(old.id)) _forget(old.id);
    }
    _sessions
      ..clear()
      ..addAll(sessions);
    if (_focusedTerminalId == null ||
        !_sessions.any((s) => s.id == _focusedTerminalId)) {
      _focusedTerminalId = _sessions.isEmpty ? null : _sessions.first.id;
    }
    refreshTerminalSubscription();
    notifyListeners();
  }

  /// Keep the visible terminal intact until a complete response is available.
  /// Live frames arriving during resync are buffered and deduplicated by offset.
  Future<void> replayHistory(String sessionId) async {
    final elapsed = Stopwatch()..start();
    final token = Object();
    _failed.remove(sessionId);
    _syncs[sessionId] = token;
    _ready.remove(sessionId);
    notifyListeners();
    final stream = _streams[sessionId];
    final since = _lastWrittenSeq[sessionId];
    try {
      final hist =
          await _client.call('terminal.history', {
                'sessionId': sessionId,
                'maxBytes': kTerminalHistoryReplayMaxBytes,
                if (_client.usesIroh) 'acceptEncoding': 'gzip',
                if (stream != null && since != null) ...{
                  'streamId': stream,
                  'sinceSeq': since,
                },
              })
              as Map<String, dynamic>;
      if (_syncs[sessionId] != token) return;
      final raw = base64Decode(hist['scrollbackBase64'] as String);
      final bytes = hist['encoding'] == 'gzip'
          ? Uint8List.fromList(gzip.decode(raw))
          : raw;
      final end = (hist['scrollbackOffsetEnd'] as num).toInt();
      final nextStream = hist['streamId'] as String?;
      DiagLog.instance.log(
        DiagCat.net,
        'Terminal ${hist['mode'] ?? 'snapshot'} ${raw.length}B / ${bytes.length}B in ${elapsed.elapsedMilliseconds} ms',
      );
      final delta = hist['mode'] == 'current' || hist['mode'] == 'replay';
      if (delta &&
          (since != end - bytes.length ||
              stream != nextStream ||
              !_xterms.containsKey(sessionId))) {
        throw const FormatException('Discontinuous terminal history');
      }
      final pending = _backlog[sessionId];
      if (pending != null &&
          pending.isNotEmpty &&
          pending.first.seqEnd - pending.first.bytes.length > end) {
        throw const FormatException(
          'Terminal output exceeded the replay buffer',
        );
      }
      if (!delta) {
        _decoders.remove(sessionId);
        _xterms[sessionId] = _buildTerminal(sessionId);
        _xtermGen[sessionId] = terminalGenerationFor(sessionId) + 1;
        _previewBuffer.remove(sessionId);
      }
      if (nextStream != null) {
        _streams[sessionId] = nextStream;
      } else {
        _streams.remove(sessionId);
      }
      final term = _xterms[sessionId]!;
      if (bytes.isNotEmpty) {
        _writeBytes(sessionId, term, bytes);
        _appendPreview(sessionId, bytes, live: false);
      }
      final time = (hist['lastDataAt'] as num?)?.toInt();
      if (time != null) _previewLastDataAt[sessionId] = time;
      _lastWrittenSeq[sessionId] = end;
      _flushBacklog(sessionId, term);
      _restoreAltBufferIfNeeded(sessionId, term);
      _clearDetachedIfSet(sessionId);
      _ready.add(sessionId);
    } catch (e) {
      if (_syncs[sessionId] != token) return;
      if (e is BackendRpcException && e.code == -32601) {
        _flushBacklog(sessionId, terminalFor(sessionId));
        _ready.add(sessionId);
      } else if (_client.isConnected) {
        _failed.add(sessionId);
        _reportError('Terminal sync failed. Reopen the session to retry.');
      }
    } finally {
      if (_syncs[sessionId] == token) {
        _syncs.remove(sessionId);
        _previewCache.remove(sessionId);
        if (canInput(sessionId)) _sendSize(sessionId);
        notifyListeners();
      }
    }
  }

  void _writeBytes(String id, Terminal term, Uint8List bytes) {
    final decoder = _decoders.putIfAbsent(
      id,
      () => const Utf8Decoder(allowMalformed: true).startChunkedConversion(
        StringConversionSink.fromStringSink(_TerminalSink(term)),
      ),
    );
    decoder.add(bytes);
  }

  /// Tell the backend which terminal ids this connection cares about. The
  /// backend defaults to subscribe-all for a connection that never calls
  /// `terminal.subscribe`; that's fine for a single-client setup but in a
  /// phone+laptop pairing it means each peer receives the other's PTY
  /// frames. Scoping to our own known sessions stops the leak.
  ///
  /// Fire-and-forget. A failure on the wire (e.g. mid-disconnect) just
  /// means we stay on the previous subscription — when the connection
  /// settles the next call rectifies it. Called from AppState on
  /// reconnect, and locally on every mutation of the known-id set.
  void refreshTerminalSubscription() {
    final ids = <String>[for (final t in _sessions) t.id];
    // Backend semantic: `terminal.subscribe` with an empty/omitted `ids` is
    // explicit subscribe-ALL (legacy compatibility). We want "subscribe to
    // exactly my zero sessions" in that case, so map empty → unsubscribe.
    final method = ids.isEmpty ? 'terminal.unsubscribe' : 'terminal.subscribe';
    final params = ids.isEmpty
        ? <String, dynamic>{}
        : {
            'ids': ids,
            if (_previews)
              'previewIds': ids
                  .where((id) => _background || !_viewing.contains(id))
                  .toList(),
          };
    _client.call(method, params).catchError((Object e) {
      if (e is BackendRpcException &&
          e.code == -1 &&
          e.message == 'not connected') {
        return <String, dynamic>{};
      }
      debugPrint('TerminalsNotifier.refreshTerminalSubscription failed: $e');
      return <String, dynamic>{};
    });
  }

  // ---- Public actions ----

  /// Create a fresh PTY session. When [workspaceId] is supplied the backend
  /// stores that workspace root as a weak link; otherwise the terminal is
  /// intentionally unbound.
  Future<TerminalSession?> createTerminal({
    String? workspaceId,
    required int cols,
    required int rows,
  }) async {
    try {
      final params = <String, dynamic>{'cols': cols, 'rows': rows};
      if (workspaceId != null) params['workspaceId'] = workspaceId;
      final r =
          await _client.call('terminal.create', params) as Map<String, dynamic>;
      final session = TerminalSession.fromJson(r);
      _sessions.add(session);
      _focusedTerminalId = session.id;
      // Fresh session — no history to fetch.
      _lastWrittenSeq[session.id] = 0;
      _ready.add(session.id);
      refreshTerminalSubscription();
      notifyListeners();
      return session;
    } catch (e) {
      _reportError('Could not create terminal: $e');
      return null;
    }
  }

  /// List external zellij sessions on the backend host. Empty when the
  /// host has no multiplexer; that's normal, not an error. Errors during
  /// the RPC bubble up so the caller (the discovery sheet) can show a
  /// retry affordance.
  Future<List<ExternalTerminalSession>> listExternalSessions() async {
    final r =
        await _client.call('terminal.listExternalSessions', const {})
            as Map<String, dynamic>;
    final raw = (r['sessions'] as List?) ?? const [];
    return raw
        .cast<Map<String, dynamic>>()
        .map(ExternalTerminalSession.fromJson)
        .toList(growable: false);
  }

  /// Adopt an external zellij session. [workspaceId] weak-links it to a
  /// workspace root when provided; omitted means unbound.
  Future<TerminalSession?> adoptExternalSession({
    String? workspaceId,
    required String sessionName,
    required int cols,
    required int rows,
  }) async {
    try {
      final params = <String, dynamic>{
        'sessionName': sessionName,
        'cols': cols,
        'rows': rows,
      };
      if (workspaceId != null) params['workspaceId'] = workspaceId;
      final r =
          await _client.call('terminal.adoptExternalSession', params)
              as Map<String, dynamic>;
      final session = TerminalSession.fromJson(r);
      _sessions.add(session);
      _focusedTerminalId = session.id;
      _lastWrittenSeq[session.id] = 0;
      _ready.add(session.id);
      refreshTerminalSubscription();
      notifyListeners();
      return session;
    } catch (e) {
      _reportError('Could not adopt session: $e');
      return null;
    }
  }

  Future<void> renameTerminal(String sessionId, String? title) async {
    try {
      final r =
          await _client.call('terminal.rename', {
                'sessionId': sessionId,
                'title': title,
              })
              as Map<String, dynamic>;
      final raw = r['session'];
      if (raw is Map<String, dynamic>) {
        _upsertSession(TerminalSession.fromJson(raw));
      }
    } catch (e) {
      _reportError('Could not rename terminal: $e');
    }
  }

  /// Tell the backend to drop the local zellij client for [sessionId]
  /// without killing the zellij server session. Local cleanup is driven
  /// by the resulting `terminal.detached` notification.
  Future<void> detachTerminal(
    String sessionId, {
    required BackendConnectionState connectionState,
  }) async {
    try {
      await _client.call('terminal.detach', {'sessionId': sessionId});
    } catch (e) {
      if (connectionState != BackendConnectionState.connected) {
        debugPrint(
          'TerminalsNotifier.detachTerminal($sessionId) dropped: '
          'disconnected mid-call ($e)',
        );
        return;
      }
      _reportError('Could not detach terminal: $e');
    }
  }

  /// Tell the backend to kill [sessionId]'s PTY. Local cleanup is driven by
  /// the resulting `terminal.exit` notification, not by this call.
  Future<void> disposeTerminal(
    String sessionId, {
    required BackendConnectionState connectionState,
  }) async {
    try {
      await _client.call('terminal.dispose', {'sessionId': sessionId});
      // terminal.exit notification will arrive and trigger cleanup.
    } catch (e) {
      // Mid-call disconnect: the UI already shows the connection banner,
      // so adding a SnackBar would just be noise. Real RPC errors
      // (e.g. "no such session" if it was already gone) we report so the
      // user understands their tap didn't visibly do anything.
      if (connectionState != BackendConnectionState.connected) {
        debugPrint(
          'TerminalsNotifier.disposeTerminal($sessionId) dropped: '
          'disconnected mid-call ($e)',
        );
        return;
      }
      _reportError('Could not close terminal: $e');
    }
  }

  void focusTerminal(String sessionId) {
    if (!_sessions.any((s) => s.id == sessionId)) return;
    _focusedTerminalId = sessionId;
    _viewing.add(sessionId);
    _client.setActivity(interactive: true);
    _previewCache.remove(sessionId);
    if (_client.isConnected && !_background) {
      refreshTerminalSubscription();
      unawaited(replayHistory(sessionId));
    }
    notifyListeners();
  }

  // ---- Notification handlers (called from AppState._onNotification) ----

  void onTerminalData(Map<String, dynamic> p) {
    final sessionId = p['sessionId'] as String;
    if (_previews && (_background || !_viewing.contains(sessionId))) return;
    final bytes = base64Decode(p['dataBase64'] as String);
    final stream = p['streamId'] as String?;
    if (stream != null) {
      final previous = _streams[sessionId];
      if (previous != null && previous != stream) {
        _resetStream(sessionId);
        if (_viewing.contains(sessionId) && !_syncs.containsKey(sessionId)) {
          unawaited(replayHistory(sessionId));
        }
      }
      _streams[sessionId] = stream;
    }
    // First data after a detach means the lazy-reattach succeeded.
    // Clear the flag so the chip stops showing "(detached)".
    final wasDetached =
        !_ready.contains(sessionId) && sessionFor(sessionId)?.detached == true;
    if (wasDetached) {
      _clearDetachedIfSet(sessionId);
      if (_viewing.contains(sessionId) && !_syncs.containsKey(sessionId)) {
        unawaited(replayHistory(sessionId));
      }
    }
    // seqEnd is required by the post-P1.5 backend. Older backends without it
    // will emit null/undefined; we tolerate that by falling back to a running
    // counter derived from chunk length so dedupe still does *something*
    // sane.
    final seqEnd =
        (p['seqEnd'] as num?)?.toInt() ??
        ((_lastWrittenSeq[sessionId] ?? 0) +
            (_backlogBytes[sessionId] ?? 0) +
            bytes.length);

    final term = _xterms[sessionId];
    final last = _lastWrittenSeq[sessionId];
    if (_viewing.contains(sessionId) &&
        canInput(sessionId) &&
        last != null &&
        seqEnd - bytes.length > last) {
      // A missing control sequence can change all subsequent screen updates.
      unawaited(replayHistory(sessionId));
    }
    if (term != null &&
        !_syncs.containsKey(sessionId) &&
        (_ready.contains(sessionId) || !_viewing.contains(sessionId))) {
      final lastSeq = _lastWrittenSeq[sessionId] ?? 0;
      if (seqEnd <= lastSeq) {
        // Already rendered as part of a history replay. Drop.
        return;
      }
      final chunkSeqStart = seqEnd - bytes.length;
      Uint8List toWrite = bytes;
      if (chunkSeqStart < lastSeq) {
        // Partial overlap with history — keep the tail past the watermark.
        final skip = lastSeq - chunkSeqStart;
        toWrite = bytes.sublist(skip);
      }
      if (toWrite.isNotEmpty) {
        _writeBytes(sessionId, term, toWrite);
        _appendPreview(sessionId, toWrite);
      }
      _lastWrittenSeq[sessionId] = seqEnd;
      return;
    }
    if (!_syncs.containsKey(sessionId)) _appendPreview(sessionId, bytes);
    // No Terminal yet — buffer with the seqEnd attached so we can dedupe on flush.
    final list = _backlog.putIfAbsent(sessionId, () => <_BacklogChunk>[]);
    list.add(_BacklogChunk(bytes: bytes, seqEnd: seqEnd));
    _backlogBytes.update(
      sessionId,
      (v) => v + bytes.length,
      ifAbsent: () => bytes.length,
    );
    // Cap total queued bytes per session.
    while ((_backlogBytes[sessionId] ?? 0) > _backlogCap && list.length > 1) {
      final head = list.removeAt(0);
      _backlogBytes[sessionId] =
          (_backlogBytes[sessionId] ?? 0) - head.bytes.length;
    }
    // Edge case: a single chunk exceeds the cap. Trim its head in place.
    if (list.length == 1 && list.first.bytes.length > _backlogCap) {
      final head = list.first;
      final trimmed = head.bytes.sublist(head.bytes.length - _backlogCap);
      list[0] = _BacklogChunk(bytes: trimmed, seqEnd: head.seqEnd);
      _backlogBytes[sessionId] = trimmed.length;
    }
  }

  /// New PTY attachments start a new byte stream, even for the same session.
  void _resetStream(String sessionId) {
    _streams.remove(sessionId);
    _decoders.remove(sessionId);
    _lastWrittenSeq.remove(sessionId);
    _backlog.remove(sessionId);
    _backlogBytes.remove(sessionId);
  }

  void onTerminalDetached(Map<String, dynamic> p) {
    final sessionId = p['sessionId'] as String?;
    if (sessionId == null) return;
    _syncs.remove(sessionId);
    _ready.remove(sessionId);
    _failed.remove(sessionId);
    _resetStream(sessionId);
    for (var i = 0; i < _sessions.length; i++) {
      if (_sessions[i].id == sessionId && !_sessions[i].detached) {
        _sessions[i] = _sessions[i].copyWith(detached: true);
      }
    }
    notifyListeners();
  }

  void onTerminalRenamed(Map<String, dynamic> p) {
    final sessionId = p['sessionId'] as String?;
    if (sessionId == null) return;
    final title = p['title'] as String?;
    var changed = false;
    for (var i = 0; i < _sessions.length; i++) {
      if (_sessions[i].id == sessionId) {
        _sessions[i] = _sessions[i].copyWith(
          title: title,
          clearTitle: title == null,
        );
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  void _clearDetachedIfSet(String sessionId) {
    var changed = false;
    for (var i = 0; i < _sessions.length; i++) {
      if (_sessions[i].id == sessionId && _sessions[i].detached) {
        _sessions[i] = _sessions[i].copyWith(detached: false);
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  void _forget(String id) {
    _resetStream(id);
    _resizeTimers.remove(id)?.cancel();
    _sizes.remove(id);
    _syncs.remove(id);
    _ready.remove(id);
    _failed.remove(id);
    _viewing.remove(id);
    _client.setActivity(interactive: _viewing.isNotEmpty);
    _xterms.remove(id);
    _xtermGen.remove(id);
    _previewBuffer.remove(id);
    _previewLastDataAt.remove(id);
    _previewCache.remove(id);
  }

  void onTerminalExit(Map<String, dynamic> p) {
    final sessionId = p['sessionId'] as String;
    _forget(sessionId);
    _sessions.removeWhere((t) => t.id == sessionId);
    if (_focusedTerminalId == sessionId) {
      _focusedTerminalId = _sessions.isNotEmpty ? _sessions.first.id : null;
    }
    refreshTerminalSubscription();
    notifyListeners();
  }

  /// A workspace close no longer owns terminal lifetime. Keep every session
  /// and only clear the volatile workspaceId shortcut; workspaceRoot remains
  /// as the stable Files jump locator.
  void onWorkspaceClosed(String workspaceId) {
    var changed = false;
    for (var i = 0; i < _sessions.length; i++) {
      if (_sessions[i].workspaceId == workspaceId) {
        _sessions[i] = _sessions[i].copyWith(clearWorkspaceId: true);
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  void _upsertSession(TerminalSession session) {
    for (var i = 0; i < _sessions.length; i++) {
      if (_sessions[i].id == session.id) {
        _sessions[i] = session;
        notifyListeners();
        return;
      }
    }
    _sessions.add(session);
    notifyListeners();
  }

  /// Hard reset for an intentional backend target switch. This is not used
  /// for transient reconnects: those keep last-known state visible until the
  /// same backend resynchronizes.
  void clearAll() {
    _onConnectionReset();
    _previews = false;
    _streams.clear();
    _decoders.clear();
    _sizes.clear();
    _previewCache.clear();
    for (final t in _resizeTimers.values) {
      t.cancel();
    }
    _resizeTimers.clear();
    _sessions.clear();
    _focusedTerminalId = null;
    _xterms.clear();
    _xtermGen.clear();
    _lastWrittenSeq.clear();
    _backlog.clear();
    _backlogBytes.clear();
    _previewBuffer.clear();
    _previewLastDataAt.clear();
    previewVersion.value = previewVersion.value + 1;
    notifyListeners();
  }

  // ---- Internals ----

  Terminal _buildTerminal(String sessionId) {
    final t = Terminal(maxLines: 5000)..trackWebLinks();
    bool lastAlt = false;
    t.addListener(() {
      final nowAlt = t.isUsingAltBuffer;
      if (nowAlt != lastAlt) {
        lastAlt = nowAlt;
        DiagLog.instance.log(
          DiagCat.mode,
          'alt-buffer ${nowAlt ? '↑on' : '↓off'} ($sessionId)',
        );
      }
    });
    // xterm emits one callback per wheel tick. Combine a synchronous burst
    // without delaying ordinary keys or letting it cross a connection epoch.
    final burst = StringBuffer();
    int? epoch;
    void send(String data) {
      if (!canInput(sessionId) || _xterms[sessionId] != t) return;
      _client
          .call('terminal.write', {
            'sessionId': sessionId,
            'dataBase64': base64Encode(utf8.encode(data)),
          })
          .catchError((Object e) {
            DiagLog.instance.log(
              DiagCat.error,
              'Terminal input unconfirmed: $e',
            );
          });
    }

    void flush() {
      if (burst.isEmpty) return;
      final data = burst.toString();
      burst.clear();
      if (epoch == _client.connectionEpoch) send(data);
    }

    t.onOutput = (data) {
      if (!canInput(sessionId) || _xterms[sessionId] != t) return;
      if (data.startsWith('\x1b[<6') ||
          data == '\x1b[A' ||
          data == '\x1b[B' ||
          data == '\x1bOA' ||
          data == '\x1bOB') {
        if (burst.isEmpty) {
          epoch = _client.connectionEpoch;
          scheduleMicrotask(flush);
        }
        burst.write(data);
        return;
      }
      flush();
      send(data);
    };
    t.onResize = (w, h, _, _) {
      if (_xterms[sessionId] != t) return;
      _sizes[sessionId] = (w, h);
      _resizeTimers.remove(sessionId)?.cancel();
      _resizeTimers[sessionId] = Timer(const Duration(milliseconds: 200), () {
        _resizeTimers.remove(sessionId);
        _sendSize(sessionId);
      });
    };
    return t;
  }

  void _sendSize(String id) {
    if (!canInput(id) || _resizeTimers.containsKey(id)) return;
    final size = _sizes.remove(id);
    if (size == null) return;
    _client
        .call('terminal.resize', {
          'sessionId': id,
          'cols': size.$1,
          'rows': size.$2,
        })
        .catchError((Object e) {
          debugPrint('terminal.resize failed: $e');
        });
  }

  /// Zellij-backed sessions run in the alt buffer, but a reconnect
  /// history-replay may lose the initial `\x1b[?1049h` when the 1 MiB
  /// circular scrollback evicts it. Inject the sequence so the Terminal
  /// enters the correct buffer mode. Harmless if already in alt buffer.
  void _restoreAltBufferIfNeeded(String sessionId, Terminal term) {
    if (term.isUsingAltBuffer) return;
    final isZellij = _sessions.any(
      (s) => s.id == sessionId && s.externalSessionId != null,
    );
    if (!isZellij) return;
    term.write('\x1b[?1049h');
    DiagLog.instance.log(
      DiagCat.mode,
      'injected ?1049h for zellij session $sessionId',
    );
  }

  /// Drain `_backlog[sessionId]` into the supplied Terminal, respecting the
  /// `_lastWrittenSeq` watermark so we don't re-render bytes already covered
  /// by a history replay.
  void _flushBacklog(String sessionId, Terminal term) {
    final pending = _backlog.remove(sessionId);
    _backlogBytes.remove(sessionId);
    if (pending == null || pending.isEmpty) return;
    final lastSeq = _lastWrittenSeq[sessionId] ?? 0;
    int newLast = lastSeq;
    for (final chunk in pending) {
      // Whole chunk already covered by history.
      if (chunk.seqEnd <= newLast) continue;
      final chunkSeqStart = chunk.seqEnd - chunk.bytes.length;
      Uint8List bytes = chunk.bytes;
      if (chunkSeqStart < newLast) {
        // Partial overlap — keep only the tail past the watermark.
        final skip = newLast - chunkSeqStart;
        bytes = chunk.bytes.sublist(skip);
      }
      if (bytes.isNotEmpty) {
        _writeBytes(sessionId, term, bytes);
      }
      newLast = chunk.seqEnd;
    }
    if (newLast > lastSeq) _lastWrittenSeq[sessionId] = newLast;
  }

  /// Append [bytes] to the per-session preview ring buffer, trim to the cap,
  /// stamp the last-data clock, and bump `previewVersion` so list rows
  /// repaint. Kept separate from the xterm write path because preview
  /// updates fan out to a dedicated listenable — they must not piggyback on
  /// the broader AppState notify cascade.
  void _appendPreview(String sessionId, Uint8List bytes, {bool live = true}) {
    if (bytes.isEmpty) return;
    final existing = _previewBuffer[sessionId];
    final take = bytes.length.clamp(0, _previewBufferCap);
    final keep = (existing?.length ?? 0).clamp(0, _previewBufferCap - take);
    final merged = Uint8List(keep + take);
    if (existing != null) {
      merged.setRange(0, keep, existing, existing.length - keep);
    }
    merged.setRange(keep, merged.length, bytes, bytes.length - take);
    _previewBuffer[sessionId] = merged;
    _previewCache.remove(sessionId);
    if (live) {
      _previewLastDataAt[sessionId] = DateTime.now().millisecondsSinceEpoch;
    }
    if (_viewing.contains(sessionId) && live) {
      _previewTimer ??= Timer(const Duration(milliseconds: 150), () {
        _previewTimer = null;
        previewVersion.value++;
      });
    } else {
      previewVersion.value++;
    }
  }

  /// Test seam: feed bytes through the preview pipeline without involving
  /// the xterm Terminal or a base64 wrap. Production code drives this via
  /// `onTerminalData`. Not marked `@visibleForTesting` because AppState
  /// re-exports it through its own `@visibleForTesting` wrapper; the
  /// `debug` prefix signals the intent.
  void debugInjectOutput(String sessionId, List<int> bytes) {
    _appendPreview(sessionId, Uint8List.fromList(bytes));
  }

  @override
  void dispose() {
    _disposed = true;
    _client.state.removeListener(_onConnection);
    _onConnectionReset();
    for (final t in _resizeTimers.values) {
      t.cancel();
    }
    _resizeTimers.clear();
    previewVersion.dispose();
    super.dispose();
  }
}

/// Last-line snapshot for the session-list preview row. Both fields can be
/// null when the session has produced no output yet.
@immutable
class TerminalPreview {
  /// ANSI-stripped, truncated last non-empty line. Null when there's nothing
  /// to show yet.
  final String? text;

  /// Epoch ms of the most recent byte that fed the preview buffer.
  final int? lastDataAt;

  /// ANSI-stripped recent output context. Not rendered directly; used by
  /// session-list heuristics that need more than the final display line.
  final String? recentText;

  const TerminalPreview({
    required this.text,
    required this.lastDataAt,
    this.recentText,
  });
}

/// Scan [terminal]'s interpreted screen buffer for the most recent line
/// the user would consider "substantive output" — i.e. shell output, not
/// the multiplexer's chrome. Starts at the cursor row (where the active
/// shell is currently writing) and walks upward, skipping rows that are
/// blank or composed entirely of decorative glyphs (box drawing, arrows,
/// nerdfont/powerline glyphs in the Private Use Area). Returns null if no
/// row in the visible viewport has substantive content.
///
/// The heuristic deliberately ignores rows below the cursor because
/// zellij / tmux / claude consistently paint their status bar there;
/// the cursor (and everything above it) tracks the focused pane's
/// content.
String? extractPreviewFromTerminal(Terminal terminal, {int maxLen = 60}) {
  final buffer = terminal.buffer;
  // Absolute index of the cursor row in the line ring. The visible
  // viewport starts at `lines.length - viewHeight` and the cursor row
  // is `viewHeight - 1` lines down from there at most.
  final cursorAbsY = buffer.absoluteCursorY;
  // Don't walk above the visible viewport — scrollback would otherwise
  // give us output from many minutes ago, which is misleading.
  final viewportTop = (buffer.lines.length - terminal.viewHeight).clamp(
    0,
    buffer.lines.length,
  );
  for (var row = cursorAbsY; row >= viewportTop; row--) {
    if (row < 0 || row >= buffer.lines.length) continue;
    final raw = buffer.lines[row].getText().trimRight();
    if (raw.isEmpty) continue;
    final stripped = _stripDecorativeChars(raw);
    if (stripped.trim().length < 2) continue;
    final line = stripped.trim();
    if (line.length <= maxLen) return line;
    return '${line.substring(0, maxLen - 1)}…';
  }
  return null;
}

/// Recent visible terminal text, stripped of decorative TUI chrome. This is
/// intentionally separate from [extractPreviewFromTerminal]: the preview row
/// should still display one concise line, while status detection can inspect
/// nearby prompt context that may span multiple rows.
String? extractRecentTextFromTerminal(Terminal terminal, {int maxLen = 512}) {
  final buffer = terminal.buffer;
  final cursorAbsY = buffer.absoluteCursorY;
  final viewportTop = (buffer.lines.length - terminal.viewHeight).clamp(
    0,
    buffer.lines.length,
  );
  final lines = <String>[];
  for (var row = viewportTop; row <= cursorAbsY; row++) {
    if (row < 0 || row >= buffer.lines.length) continue;
    final raw = buffer.lines[row].getText().trimRight();
    if (raw.isEmpty) continue;
    final stripped = _stripDecorativeChars(raw).trim();
    if (stripped.length < 2) continue;
    lines.add(stripped);
  }
  if (lines.isEmpty) return null;
  return _tail(lines.join('\n'), maxLen);
}

/// Remove decorative-only Unicode ranges that frame TUIs use to draw
/// chrome (box drawing, block elements, geometric shapes, arrows,
/// Private Use Area glyphs from nerdfont/powerline). Anything left is
/// "real" text the user would recognise.
String _stripDecorativeChars(String s) {
  final out = StringBuffer();
  for (final rune in s.runes) {
    // Box Drawing 2500–257F, Block Elements 2580–259F,
    // Geometric Shapes 25A0–25FF, Arrows 2190–21FF,
    // Supplemental Arrows 2B00–2BFF, Misc Tech 2300–23FF (often used
    // for power-line separators), PUA E000–F8FF (nerdfont).
    if ((rune >= 0x2190 && rune <= 0x21FF) ||
        (rune >= 0x2300 && rune <= 0x23FF) ||
        (rune >= 0x2500 && rune <= 0x257F) ||
        (rune >= 0x2580 && rune <= 0x259F) ||
        (rune >= 0x25A0 && rune <= 0x25FF) ||
        (rune >= 0x2B00 && rune <= 0x2BFF) ||
        (rune >= 0xE000 && rune <= 0xF8FF)) {
      continue;
    }
    out.writeCharCode(rune);
  }
  return out.toString();
}

/// Strip ANSI escape sequences from [bytes] (interpreted as UTF-8) and
/// return the last non-empty line, truncated to [maxLen] graphemes with an
/// ellipsis. Pure / no I/O — exposed at top level so tests can pin the
/// stripping behavior without instantiating a TerminalsNotifier.
String? extractPreviewLine(Uint8List bytes, {int maxLen = 60}) {
  if (bytes.isEmpty) return null;
  final stripped = _stripAnsiAndControls(bytes);
  final lines = stripped.split('\n');
  for (var i = lines.length - 1; i >= 0; i--) {
    final line = lines[i].replaceAll('\r', '').trimRight();
    if (line.trim().isEmpty) continue;
    if (line.length <= maxLen) return line;
    // Truncate at the maxLen boundary; the ellipsis itself counts toward
    // the cap so the displayed string never exceeds maxLen chars.
    return '${line.substring(0, maxLen - 1)}…';
  }
  return null;
}

String? extractRecentText(Uint8List bytes, {int maxLen = 512}) {
  if (bytes.isEmpty) return null;
  final stripped = _stripAnsiAndControls(bytes);
  final lines = [
    for (final line in stripped.split('\n'))
      if (line.replaceAll('\r', '').trim().isNotEmpty)
        line.replaceAll('\r', '').trimRight(),
  ];
  if (lines.isEmpty) return null;
  return _tail(lines.join('\n'), maxLen);
}

String _stripAnsiAndControls(Uint8List bytes) {
  final raw = utf8.decode(bytes, allowMalformed: true);
  // Order matters: OSC first (it embeds CSI-like chars), then CSI, then
  // single-byte ESC introducers. Carriage returns inside a line collapse to
  // empty so a `progress…\r` doesn't leave the cursor return as preview text.
  return raw
      .replaceAll(RegExp(r'\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)'), '')
      .replaceAll(RegExp(r'\x1B\[[0-9;?]*[ -/]*[@-~]'), '')
      .replaceAll(RegExp(r'\x1B[@-Z\\-_]'), '')
      .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '');
}

String _tail(String text, int maxLen) {
  if (text.length <= maxLen) return text;
  return text.substring(text.length - maxLen);
}

class _BacklogChunk {
  final Uint8List bytes;
  final int seqEnd;
  const _BacklogChunk({required this.bytes, required this.seqEnd});
}

class _TerminalSink implements StringSink {
  _TerminalSink(this.terminal);
  final Terminal terminal;
  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      write(objects.join(separator));
  @override
  void writeln([Object? obj = '']) => write('$obj\n');
  @override
  void write(Object? obj) {
    final text = obj.toString();
    sniffDecModes(text);
    terminal.write(text);
  }
}
