// WebSocket JSON-RPC client with WeChat-style always-on connection.
//
// Lifecycle:
//   configure(host, port, token) — remember settings.
//   start()                      — open + keep reopening until userDisconnect().
//   userDisconnect()             — stop and never auto-reconnect.
//   call(method, params)         — JSON-RPC request; only safe reads queue during reconnect.
//
// Resilience model:
//   * Auto-reconnect with exponential backoff [1, 2, 4, 8, 16, 30, 30, …] s,
//     reset on successful handshake.
//   * Connectivity-aware: stay in `waitingForNetwork` while the OS reports
//     no link; reconnect immediately on link restore.
//   * App-lifecycle aware: external code can call [requestReconnectNow] when
//     the app comes back to the foreground.
//   * Heartbeat: `system.ping` every 25 s; force-close after 10 s of silence.
//   * Outbound queue: only safe reads may wait for reconnection.
//
// The state machine is intentionally explicit so the UI can render the
// "Connecting…" banner without false-positive red errors on transient drops.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:web_socket_channel/status.dart' as ws_status;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'services/diag_log.dart';
import 'settings_store.dart';
import 'version.dart';

/// Notification method names the backend pushes. Listed as constants so flow
/// control in AppState doesn't switch on bare strings — see
/// docs/conventions.md §2 (Single source of truth: AppState).
class BackendNotifications {
  BackendNotifications._();
  static const String terminalPreview = 'terminal.preview';
  static const String terminalData = 'terminal.data';
  static const String terminalExit = 'terminal.exit';
  static const String terminalDetached = 'terminal.detached';
  static const String terminalRenamed = 'terminal.renamed';
  static const String workspaceClosed = 'workspace.closed';
  static const String workspaceTreeDelta = 'workspace.tree.delta';
  static const String workspaceDecorationDelta = 'workspace.decoration.delta';
  static const String workspaceDecorationSnapshot =
      'workspace.decoration.snapshot';
  static const String workspaceHeadChanged = 'workspace.head.changed';
  static const String workspaceCommitAdded = 'workspace.commit.added';
  static const String notificationShow = 'notification.show';
  static const String notificationReadChanged = 'notification.readChanged';
  static const String notificationDeleted = 'notification.deleted';
  static const String notificationSuperseded = 'notification.superseded';
  static const String pluginStateChanged = 'plugin.stateChanged';
}

/// Permanent-error JSON-RPC code returned by the backend on a failed
/// `auth.handshake`. Mirrors `RPC_ERR.unauthorized` on the server side.
const int kRpcUnauthorized = -32002;

enum BackendConnectionState {
  /// No socket; either never started or [userDisconnect] was called.
  disconnected,

  /// First connect attempt is in flight (TCP + handshake).
  connecting,

  /// Handshake succeeded; live and serviceable.
  connected,

  /// Lost a previously-good connection; backoff retry loop is running.
  reconnecting,

  /// OS reports no connectivity. Backoff is paused; we will retry the moment
  /// connectivity returns.
  waitingForNetwork,

  /// Permanent error (e.g. unauthorized). Stays here until [configure] +
  /// [start] are called again.
  failed,
}

class BackendNotification {
  final String method;
  final dynamic params;
  const BackendNotification(this.method, this.params);
}

class BackendRpcException implements Exception {
  final int code;
  final String message;
  final dynamic data;
  BackendRpcException(this.code, this.message, [this.data]);
  @override
  String toString() => 'BackendRpcException($code): $message';
}

/// Implementation contract for the OS-connectivity probe. The default
/// implementation in `main.dart` wires this to `connectivity_plus`; tests
/// can substitute a fake.
abstract class ConnectivityProbe {
  /// Emits `true` when there's at least one usable link (wifi/mobile/etc).
  Stream<bool> get changes;

  /// One-shot current state.
  Future<bool> isOnline();
}

/// A `ConnectivityProbe` that always reports "online". Used when the host
/// platform doesn't surface connectivity info — degrades gracefully to "just
/// rely on the socket + heartbeat".
class AlwaysOnlineProbe implements ConnectivityProbe {
  @override
  Stream<bool> get changes => const Stream.empty();
  @override
  Future<bool> isOnline() async => true;
}

/// Tunables for the always-on transport layer. Defaults are the values
/// production has shipped with since v0; tests inject a fast variant to
/// avoid 15 s waits in the queue-budget path.
@immutable
class BackendClientTiming {
  /// Heartbeat ping cadence. 25 s detects a silently dropped NAT entry
  /// well before the typical 60–120 s carrier idle timeout, while staying
  /// cheap enough that always-on is acceptable.
  final Duration heartbeatInterval;

  /// How long we wait for the pong before force-closing.
  final Duration heartbeatGrace;

  /// How long a queued call sits hoping for a reconnect before failing
  /// with "connection unavailable".
  final Duration queueBudget;
  final Duration connectTimeout;
  final Duration handshakeTimeout;
  final Duration rpcTimeout;

  /// Reconnect backoff schedule, capped at the last entry.
  final List<Duration> backoff;

  const BackendClientTiming({
    this.heartbeatInterval = const Duration(seconds: 25),
    this.heartbeatGrace = const Duration(seconds: 10),
    this.connectTimeout = const Duration(seconds: 12),
    this.handshakeTimeout = const Duration(seconds: 8),
    this.rpcTimeout = const Duration(seconds: 45),
    this.queueBudget = const Duration(seconds: 15),
    this.backoff = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
      Duration(seconds: 16),
      Duration(seconds: 30),
    ],
  });
}

const BackendClientTiming _kDefaultTiming = BackendClientTiming();

class BackendClient {
  BackendClient({ConnectivityProbe? probe, BackendClientTiming? timing})
    : _probe = probe ?? AlwaysOnlineProbe(),
      _timing = timing ?? _kDefaultTiming;

  final ConnectivityProbe _probe;
  final BackendClientTiming _timing;
  StreamSubscription<bool>? _connectivitySub;

  /// Current connection state. Listenable for UI.
  final ValueNotifier<BackendConnectionState> state = ValueNotifier(
    BackendConnectionState.disconnected,
  );

  /// Last failure message; cleared on successful handshake.
  final ValueNotifier<String?> lastError = ValueNotifier(null);

  /// Server-provided default cwd from handshake. Empty until first connect.
  String defaultCwd = '';

  /// Server-provided backend version from handshake. Empty until connected.
  String serverVersion = '';

  // --- Configured settings (set by configure()) ---
  String? _host;
  int? _port;
  String? _token;
  String? _deviceId;
  BackendTransport _transport = BackendTransport.websocket;
  String? _irohTicket;
  String? _irohAlpn;
  IrohRelaySettings? _irohRelay;

  // --- Socket / RPC plumbing ---
  _RpcSocket? _channel;
  StreamSubscription<dynamic>? _sub;
  int _nextId = 1;
  final Map<int, Completer<dynamic>> _pending = {};
  final StreamController<BackendNotification> _notifs =
      StreamController.broadcast();

  // --- Reconnect state ---
  bool _userStop = true; // true until start() is called
  int _backoffStep = 0;
  Timer? _reconnectTimer;
  bool _online = true;

  // --- Heartbeat state ---
  Timer? _heartbeatTimer;
  int _epoch = 0;
  bool _probing = false;
  bool _interactive = false;
  bool _background = false;
  final _random = math.Random();
  bool get usesIroh => _transport == BackendTransport.iroh;
  int get connectionEpoch => _epoch;

  void setActivity({bool? interactive, bool? background}) {
    final previous = (_interactive, _background);
    _interactive = interactive ?? _interactive;
    _background = background ?? _background;
    if (previous != (_interactive, _background) && isConnected) {
      _startHeartbeat();
    }
  }

  // --- Outbound queue ---
  final List<_QueuedCall> _queue = [];

  Stream<BackendNotification> get notifications => _notifs.stream;
  bool get isConnected => state.value == BackendConnectionState.connected;

  /// Set the target endpoint. Does not initiate a connection — call
  /// [start] when ready.
  void configure({
    required String host,
    required int port,
    required String token,
    BackendTransport transport = BackendTransport.websocket,
    String? irohTicket,
    String? irohAlpn,
    IrohRelaySettings? irohRelay,
    String? deviceId,
  }) {
    _host = host;
    _port = port;
    _token = token;
    _transport = transport;
    _irohTicket = irohTicket;
    _irohAlpn = irohAlpn;
    _irohRelay = irohRelay;
    _deviceId = deviceId;
  }

  /// Update the device id passed in `auth.handshake.client.deviceId`.
  /// Safe to call before [start]; if called after a successful handshake the
  /// new id only takes effect on the next reconnect (the backend reads
  /// deviceId once per connection — see notifications design §4.5).
  // ignore: avoid_setters_without_getters
  set deviceId(String? id) {
    _deviceId = id;
  }

  /// Begin (or restart) the auto-reconnect loop. Idempotent.
  Future<void> start() async {
    if (!_userStop) return;
    _userStop = false;
    final epoch = ++_epoch;
    _backoffStep = 0;
    // Subscribe to connectivity once.
    _connectivitySub ??= _probe.changes.listen(_onConnectivity);
    try {
      final online = await _probe.isOnline();
      if (_epoch != epoch) return;
      _online = online;
    } catch (_) {
      if (_epoch != epoch) return;
      _online = true; // fail open
    }
    if (!_online) {
      state.value = BackendConnectionState.waitingForNetwork;
      return;
    }
    await _attemptConnect(reset: true);
  }

  /// Permanent stop. Cancels timers, drops queued calls, closes the socket.
  /// The caller is expected to call [configure] + [start] again to come back.
  Future<void> userDisconnect() async {
    _userStop = true;
    _cancelReconnect();
    _stopHeartbeat();
    _drainQueue('user disconnected');
    _closeSocket();
    defaultCwd = '';
    serverVersion = '';
    state.value = BackendConnectionState.disconnected;
    lastError.value = null;
  }

  /// Force an immediate reconnect attempt. Used by the app-lifecycle observer
  /// on `resumed` to short-circuit the backoff timer.
  void requestReconnectNow() {
    if (_userStop) return;
    if (state.value == BackendConnectionState.connected) {
      _probeConnectedSocket();
      return;
    }
    if (state.value == BackendConnectionState.failed ||
        state.value == BackendConnectionState.connecting) {
      return;
    }
    if (!_online) {
      // Pointless — we'll reconnect when connectivity returns.
      return;
    }
    _cancelReconnect();
    _backoffStep = 0;
    unawaited(_attemptConnect(reset: true));
  }

  Future<void> _probeConnectedSocket({Duration? grace}) async {
    if (_probing || !isConnected) return;
    final epoch = _epoch;
    _probing = true;
    final elapsed = Stopwatch()..start();
    try {
      await _rawCall('system.ping', const {}, grace ?? _resumeProbeTimeout());
      DiagLog.instance.log(
        DiagCat.net,
        'RTT ${elapsed.elapsedMilliseconds} ms',
      );
    } catch (e) {
      if (_epoch != epoch) return;
      lastError.value = 'heartbeat failed: $e';
      _onSocketGone();
    } finally {
      if (_epoch == epoch) _probing = false;
    }
  }

  Duration _resumeProbeTimeout() {
    const cap = Duration(seconds: 2);
    return _timing.heartbeatGrace < cap ? _timing.heartbeatGrace : cap;
  }

  void _onConnectivity(bool online) {
    _online = online;
    if (_userStop) return;
    if (!online) {
      // Lose link → park in waitingForNetwork until it comes back.
      _cancelReconnect();
      _stopHeartbeat();
      _closeSocket();
      if (state.value != BackendConnectionState.failed) {
        state.value = BackendConnectionState.waitingForNetwork;
      }
      return;
    }
    if (isConnected) {
      // A Wi-Fi to cellular handoff may never report an offline state.
      unawaited(_probeConnectedSocket());
      return;
    }
    // Online again. If we're not already connected/connecting, reconnect ASAP.
    if (state.value == BackendConnectionState.waitingForNetwork ||
        state.value == BackendConnectionState.reconnecting) {
      _backoffStep = 0;
      _cancelReconnect();
      unawaited(_attemptConnect(reset: true));
    }
  }

  Future<void> _attemptConnect({required bool reset}) async {
    if (_userStop) return;
    final host = _host, port = _port, token = _token;
    if (kPrivateIroh &&
        _transport == BackendTransport.iroh &&
        (_irohRelay == null || _irohRelay!.isN0)) {
      const message =
          'Public Iroh discovery is disabled. Pair again using the private relay QR code.';
      lastError.value = message;
      _drainQueue(message);
      state.value = BackendConnectionState.failed;
      return;
    }
    if (token == null) {
      state.value = BackendConnectionState.failed;
      lastError.value = 'no settings configured';
      return;
    }
    _cancelReconnect();
    if (reset) {
      // First attempt in a (re)start sequence.
      state.value =
          state.value == BackendConnectionState.disconnected ||
              state.value == BackendConnectionState.waitingForNetwork
          ? BackendConnectionState.connecting
          : (state.value == BackendConnectionState.connected
                ? BackendConnectionState.reconnecting
                : state.value);
    }

    final previous = _channel;
    if (previous != null) _closeSocket();
    final epoch = ++_epoch;
    bool stale() => epoch != _epoch || _userStop;
    try {
      final opening = _openSocket(host: host, port: port);
      // Native Iroh dials can finish after a timeout or a backend switch.
      unawaited(
        opening.then<void>((socket) {
          if (stale()) _release(socket);
        }, onError: (Object _) {}),
      );
      final ch = await opening.timeout(_timing.connectTimeout);
      if (stale()) return;
      _channel = ch;
      await ch.ready.timeout(_timing.connectTimeout);
      if (stale()) return;
      _sub = ch.stream.listen(
        (raw) {
          if (!stale()) _onMessage(raw);
        },
        onError: (Object e) {
          if (stale()) return;
          lastError.value = 'socket error: $e';
          _onSocketGone();
        },
        onDone: () {
          if (!stale()) _onSocketGone();
        },
        cancelOnError: true,
      );
    } catch (e) {
      if (stale()) return;
      lastError.value = 'connect failed: $e';
      _closeSocket();
      _scheduleReconnect();
      return;
    }

    try {
      final clientInfo = <String, dynamic>{
        'name': 'openvsmobile-flutter',
        'terminalDelivery': 'scoped',
        // `version` mirrors the kBackendVersion constant so it stays in
        // lockstep with the release tag; no second source of truth.
        'version': kBackendVersion,
      };
      // `deviceId` is a stable per-install UUID used by the notification
      // system to sync read state across reconnects and across devices. The
      // backend reads it from `client.deviceId` on the handshake. See
      // design §4.5 "Multi-device semantics".
      final did = _deviceId;
      if (did != null && did.isNotEmpty) {
        clientInfo['deviceId'] = did;
      }
      final hsResult =
          await _rawCall('auth.handshake', {
                'token': token,
                'protocolVersion': '1.0',
                'client': clientInfo,
              }, _timing.handshakeTimeout)
              as Map<String, dynamic>;
      if (stale()) return;
      final cwd = hsResult['defaultCwd'];
      defaultCwd = cwd is String ? cwd : '/';
      final version = hsResult['serverVersion'];
      serverVersion = version is String ? version : '';
    } on BackendRpcException catch (e) {
      if (stale()) return;
      // Auth failure is permanent — user has to fix settings.
      if (e.code == kRpcUnauthorized) {
        lastError.value = 'auth failed: ${e.message}';
        _closeSocket();
        _drainQueue('auth failed');
        state.value = BackendConnectionState.failed;
        return;
      }
      lastError.value = 'handshake error: ${e.message}';
      _closeSocket();
      _scheduleReconnect();
      return;
    } catch (e) {
      if (stale()) return;
      lastError.value = 'handshake failed: $e';
      _closeSocket();
      _scheduleReconnect();
      return;
    }

    // Success.
    _backoffStep = 0;
    lastError.value = null;
    state.value = BackendConnectionState.connected;
    _startHeartbeat();
    _flushQueue();
  }

  Future<_RpcSocket> _openSocket({String? host, int? port}) async {
    switch (_transport) {
      case BackendTransport.websocket:
        if (host == null || port == null) {
          throw StateError('missing WebSocket host/port');
        }
        final uri = Uri.parse('ws://$host:$port/rpc');
        return _WebSocketRpcSocket(WebSocketChannel.connect(uri));
      case BackendTransport.iroh:
        final ticket = _irohTicket;
        if (ticket == null || ticket.trim().isEmpty) {
          throw StateError('missing Iroh ticket');
        }
        return _IrohRpcSocket.connect(
          ticket: ticket.trim(),
          alpn: (_irohAlpn == null || _irohAlpn!.trim().isEmpty)
              ? 'openvsmobile.rpc.v1'
              : _irohAlpn!.trim(),
          relay: _irohRelay,
        );
    }
  }

  void _onSocketGone() {
    if (_channel == null) return;
    _closeSocket();
    if (_userStop) {
      state.value = BackendConnectionState.disconnected;
      return;
    }
    if (state.value == BackendConnectionState.failed) {
      return;
    }

    if (lastError.value == null || lastError.value!.isEmpty) {
      lastError.value = 'socket closed';
    }
    if (!_online) {
      state.value = BackendConnectionState.waitingForNetwork;
      return;
    }
    state.value = BackendConnectionState.reconnecting;
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_userStop) return;
    if (!_online) {
      state.value = BackendConnectionState.waitingForNetwork;
      return;
    }
    _cancelReconnect();
    final backoff = _timing.backoff;
    final delay = backoff[_backoffStep.clamp(0, backoff.length - 1)];
    _backoffStep++;
    state.value = BackendConnectionState.reconnecting;
    final jitter = Duration(
      milliseconds: _random.nextInt(delay.inMilliseconds ~/ 5 + 1),
    );
    DiagLog.instance.log(
      DiagCat.net,
      'Reconnect #$_backoffStep in ${(delay - jitter).inMilliseconds} ms',
    );
    _reconnectTimer = Timer(delay - jitter, () {
      unawaited(_attemptConnect(reset: false));
    });
  }

  void _cancelReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  // ---- Heartbeat ----

  void _startHeartbeat() {
    _stopHeartbeat();
    final fast = _interactive && !_background;
    final interval = _background
        ? const Duration(seconds: 45)
        : fast
        ? const Duration(seconds: 5)
        : _timing.heartbeatInterval;
    _heartbeatTimer = Timer.periodic(interval, (_) {
      unawaited(
        _probeConnectedSocket(
          grace: fast ? const Duration(seconds: 3) : _timing.heartbeatGrace,
        ),
      );
    });
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  // Unknown methods may have side effects. Never replay input or mutations.
  static const _resumableReads = {
    'fs.readFile',
    'fs.listDir',
    'git.log',
    'git.diff',
    'git.status',
    'workspace.list',
    'workspace.current',
    'workspace.findFiles',
  };

  Future<dynamic> call(String method, [Map<String, dynamic>? params]) {
    final s = state.value;
    if (s == BackendConnectionState.connected) {
      return _rawCall(method, params);
    }
    if (!_resumableReads.contains(method) ||
        _queue.length >= 128 ||
        s == BackendConnectionState.disconnected ||
        s == BackendConnectionState.failed) {
      return Future.error(BackendRpcException(-1, 'not connected'));
    }
    // In a transitional state — queue.
    final completer = Completer<dynamic>();
    final entry = _QueuedCall(
      method: method,
      params: params,
      completer: completer,
    );
    entry.timer = Timer(_timing.queueBudget, () {
      if (_queue.remove(entry) && !completer.isCompleted) {
        completer.completeError(
          BackendRpcException(-1, 'connection unavailable'),
        );
      }
    });
    _queue.add(entry);
    return completer.future;
  }

  void _flushQueue() {
    final drained = List<_QueuedCall>.from(_queue);
    _queue.clear();
    for (final q in drained) {
      q.timer?.cancel();
      if (q.completer.isCompleted) continue;
      _rawCall(
        q.method,
        q.params,
      ).then(q.completer.complete, onError: q.completer.completeError);
    }
  }

  void _drainQueue(String reason) {
    final drained = List<_QueuedCall>.from(_queue);
    _queue.clear();
    for (final q in drained) {
      q.timer?.cancel();
      if (!q.completer.isCompleted) {
        q.completer.completeError(BackendRpcException(-1, reason));
      }
    }
  }

  // ---- Wire send/recv ----

  Future<dynamic> _rawCall(
    String method, [
    Map<String, dynamic>? params,
    Duration? timeout,
  ]) {
    final ch = _channel;
    if (ch == null) {
      return Future.error(BackendRpcException(-1, 'not connected'));
    }
    final id = _nextId++;
    final completer = Completer<dynamic>();
    _pending[id] = completer;
    final frame = <String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
    };
    if (params != null) frame['params'] = params;
    try {
      ch.sink.add(jsonEncode(frame));
    } catch (e) {
      _pending.remove(id);
      return Future.error(BackendRpcException(-1, 'send failed: $e'));
    }
    return completer.future.timeout(
      timeout ?? _timing.rpcTimeout,
      onTimeout: () {
        _pending.remove(id);
        throw BackendRpcException(-1, '$method timed out');
      },
    );
  }

  void _release(_RpcSocket socket) {
    unawaited(socket.sink.close(ws_status.normalClosure).catchError((_) {}));
  }

  // Invalidate callbacks synchronously. A slow WebSocket close handshake
  // must never block recovery or clear a replacement connection.
  void _closeSocket() {
    ++_epoch;
    _probing = false;
    _stopHeartbeat();
    final sub = _sub;
    final ch = _channel;
    _sub = null;
    _channel = null;
    unawaited(sub?.cancel().catchError((_) {}));
    if (ch != null) _release(ch);
    _failPending('socket closed');
  }

  void _failPending(String reason) {
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(BackendRpcException(-1, reason));
      }
    }
    _pending.clear();
  }

  void _onMessage(dynamic raw) {
    final String text;
    if (raw is String) {
      text = raw;
    } else if (raw is List<int>) {
      text = utf8.decode(raw);
    } else {
      return;
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    final id = decoded['id'];
    if (id != null) {
      final completer = _pending.remove(id is int ? id : (id as num).toInt());
      if (completer == null) return;
      if (decoded.containsKey('error')) {
        final err = decoded['error'] as Map<String, dynamic>;
        completer.completeError(
          BackendRpcException(
            (err['code'] as num).toInt(),
            err['message'] as String? ?? 'error',
            err['data'],
          ),
        );
      } else {
        completer.complete(decoded['result']);
      }
      return;
    }
    final method = decoded['method'];
    if (method is String) {
      _notifs.add(BackendNotification(method, decoded['params']));
    }
  }

  Future<void> dispose() async {
    await userDisconnect();
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    await _notifs.close();
    state.dispose();
    lastError.dispose();
  }
}

class _QueuedCall {
  final String method;
  final Map<String, dynamic>? params;
  final Completer<dynamic> completer;
  Timer? timer;
  _QueuedCall({
    required this.method,
    required this.params,
    required this.completer,
  });
}

abstract class _RpcSocket {
  Future<void> get ready;
  Stream<dynamic> get stream;
  _RpcSink get sink;
}

abstract class _RpcSink {
  void add(Object? data);
  Future<void> close([int? closeCode, String? closeReason]);
}

class _WebSocketRpcSocket implements _RpcSocket {
  final WebSocketChannel _channel;
  _WebSocketRpcSocket(this._channel);

  @override
  Future<void> get ready => _channel.ready;

  @override
  Stream<dynamic> get stream => _channel.stream;

  @override
  _RpcSink get sink => _WebSocketRpcSink(_channel.sink);
}

class _WebSocketRpcSink implements _RpcSink {
  final WebSocketSink _sink;
  _WebSocketRpcSink(this._sink);

  @override
  void add(Object? data) => _sink.add(data);

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    await _sink.close(closeCode, closeReason);
  }
}

class _IrohRpcSocket implements _RpcSocket {
  static const MethodChannel _methods = MethodChannel(
    'dev.lincyaw.mobilecode/iroh_rpc',
  );
  static const EventChannel _events = EventChannel(
    'dev.lincyaw.mobilecode/iroh_rpc_events',
  );
  static Stream<dynamic>? _sharedEvents;

  final int _id;
  final StreamController<dynamic> _controller = StreamController.broadcast();
  late final StreamSubscription<dynamic> _sub;
  bool _closed = false;

  _IrohRpcSocket._(this._id) {
    _sharedEvents ??= _events.receiveBroadcastStream().asBroadcastStream();
    _sub = _sharedEvents!.listen(
      _onEvent,
      onError: _controller.addError,
      cancelOnError: false,
    );
  }

  static Future<_IrohRpcSocket> connect({
    required String ticket,
    required String alpn,
    IrohRelaySettings? relay,
  }) async {
    final id = await _methods.invokeMethod<int>('connect', {
      'ticket': ticket,
      'alpn': alpn,
      if (relay != null && !relay.isN0) 'relay': relay.toJson(),
    });
    if (id == null) {
      throw StateError('Iroh connect returned no connection id');
    }
    return _IrohRpcSocket._(id);
  }

  @override
  Future<void> get ready => Future<void>.value();

  @override
  Stream<dynamic> get stream => _controller.stream;

  @override
  _RpcSink get sink => _IrohRpcSink(this);

  void _onEvent(dynamic raw) {
    if (_closed || raw is! Map) return;
    final id = raw['id'];
    if (id is! int || id != _id) return;
    final type = raw['type'];
    switch (type) {
      case 'message':
        final text = raw['text'];
        if (text is String) _controller.add(text);
      case 'closed':
        final reason = raw['reason'];
        if (reason is String && reason.isNotEmpty) {
          DiagLog.instance.log(DiagCat.iroh, 'closed → $reason');
          _controller.addError(
            PlatformException(code: 'IROH_CLOSED', message: reason),
          );
        } else {
          DiagLog.instance.log(DiagCat.iroh, 'closed');
        }
        unawaited(_finishClosed());
      case 'error':
        final message = raw['message'] as String? ?? 'Iroh transport error';
        DiagLog.instance.log(DiagCat.iroh, 'error → $message');
        _controller.addError(
          PlatformException(code: 'IROH_ERROR', message: message),
        );
        unawaited(_finishClosed());
    }
  }

  Future<void> send(String text) async {
    await _methods.invokeMethod<void>('send', {'id': _id, 'text': text});
  }

  Future<void> close([int? closeCode, String? closeReason]) async {
    if (_closed) return;
    try {
      await _methods.invokeMethod<void>('close', {
        'id': _id,
        'code': ?closeCode,
        'reason': ?closeReason,
      });
    } finally {
      await _finishClosed();
    }
  }

  Future<void> _finishClosed() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    await _controller.close();
  }
}

class _IrohRpcSink implements _RpcSink {
  final _IrohRpcSocket _socket;
  _IrohRpcSink(this._socket);

  @override
  void add(Object? data) {
    unawaited(
      _socket.send(data.toString()).catchError((Object e) {
        if (!_socket._closed) _socket._controller.addError(e);
      }),
    );
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) =>
      _socket.close(closeCode, closeReason);
}
