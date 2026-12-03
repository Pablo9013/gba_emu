// LAN discovery for Wi-Fi link play (v2.0 M3): a thin Dart wrapper over the
// Android NSD (mDNS) platform channel (see android/.../NsdHelper.kt). The host
// advertises {name, port}; the joiner browses and gets a live list of reachable
// hosts, so nobody has to type an IP. Pure convenience on top of the net link —
// manual IP entry stays as a fallback. No-op (empty results) on platforms that
// don't wire the channel (desktop/iOS), so callers never need a platform check.

import 'dart:async';

import 'package:flutter/services.dart';

/// A host advertising itself on the LAN: display [name] at [host]:[port].
class DiscoveredHost {
  const DiscoveredHost(this.name, this.host, this.port);
  final String name;
  final String host;
  final int port;

  @override
  bool operator ==(Object other) =>
      other is DiscoveredHost && other.name == name && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(name, host, port);
}

class WifiDiscovery {
  static const _method = MethodChannel('gba/nsd');
  static const _events = EventChannel('gba/nsd_events');

  StreamSubscription<dynamic>? _sub;
  final _byName = <String, DiscoveredHost>{};
  final _controller = StreamController<List<DiscoveredHost>>.broadcast();

  /// Advertise this device as a joinable host. Safe to call again (re-registers).
  Future<void> advertise({required String name, required int port}) async {
    try {
      await _method.invokeMethod<void>('advertise', {'name': name, 'port': port});
    } on MissingPluginException {
      // Platform without the channel: no-op.
    } on PlatformException {
      // Advertising unavailable: the manual-IP path still works.
    }
  }

  /// Stop advertising. Safe to call when not advertising.
  Future<void> stopAdvertise() async {
    try {
      await _method.invokeMethod<void>('stopAdvertise');
    } on MissingPluginException {
      // no-op
    } on PlatformException {
      // no-op
    }
  }

  /// Start browsing for hosts. The returned stream emits the full current list
  /// each time a host appears or disappears (starts with an empty list).
  Stream<List<DiscoveredHost>> discover() {
    _byName.clear();
    _sub ??= _events.receiveBroadcastStream().listen(_onEvent, onError: (_) {});
    try {
      _method.invokeMethod<void>('startDiscovery');
    } on MissingPluginException {
      // no channel: the stream simply stays empty.
    } on PlatformException {
      // ignore
    }
    scheduleMicrotask(() => _controller.add(const []));
    return _controller.stream;
  }

  /// Stop browsing and clear the discovered list.
  Future<void> stopDiscovery() async {
    await _sub?.cancel();
    _sub = null;
    _byName.clear();
    try {
      await _method.invokeMethod<void>('stopDiscovery');
    } on MissingPluginException {
      // no-op
    } on PlatformException {
      // no-op
    }
    if (!_controller.isClosed) _controller.add(const []);
  }

  void _onEvent(dynamic raw) {
    if (raw is! Map) return;
    final event = raw['event'];
    final name = raw['name'] as String?;
    if (name == null) return;
    if (event == 'resolved') {
      final host = raw['host'] as String?;
      final port = raw['port'] as int?;
      if (host == null || port == null || port == 0) return;
      _byName[name] = DiscoveredHost(name, host, port);
    } else if (event == 'lost') {
      _byName.remove(name);
    } else {
      return;
    }
    if (!_controller.isClosed) {
      _controller.add(List.unmodifiable(_byName.values));
    }
  }

  Future<void> dispose() async {
    await stopDiscovery();
    await stopAdvertise();
    await _controller.close();
  }
}
