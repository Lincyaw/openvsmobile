import 'dart:async';

import 'package:flutter/foundation.dart';

import '../backend_client.dart';

enum PortDiscoveryIssue { unsupported, unavailable }

/// A snapshot of backend-local listeners, shared for one backend session.
/// Only the visible Ports tab requests snapshots. A transient disconnect
/// keeps the last result, while an intentional backend switch clears it.
class PortsModel extends ChangeNotifier {
  PortsModel(this._client);

  final BackendClient _client;
  int _request = 0;
  bool _visible = false;
  List<int> _ports = const [];
  bool _loading = false;
  PortDiscoveryIssue? _issue;

  List<int> get ports => _ports;
  bool get loading => _loading;
  PortDiscoveryIssue? get issue => _issue;

  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (visible) {
      _client.state.addListener(_onConnection);
      _onConnection();
    } else {
      _client.state.removeListener(_onConnection);
      _request++;
      _loading = false;
    }
  }

  void resetLocal() {
    _request++;
    _ports = const [];
    _loading = false;
    _issue = null;
    notifyListeners();
  }

  void _onConnection() {
    if (_client.isConnected) {
      unawaited(_load());
    } else {
      _request++;
      _loading = false;
      notifyListeners();
    }
  }

  Future<void> _load() async {
    final request = ++_request;
    _loading = true;
    notifyListeners();
    try {
      final result = await _client.call('ports.list') as Map<String, dynamic>;
      if (request != _request) return;
      _ports = List<int>.unmodifiable(result['ports'] as List);
      _issue = null;
    } catch (error) {
      if (request != _request) return;
      _issue = error is BackendRpcException && error.code == -32601
          ? PortDiscoveryIssue.unsupported
          : PortDiscoveryIssue.unavailable;
      _ports = const [];
    } finally {
      if (request == _request) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    setVisible(false);
    super.dispose();
  }
}
