// LAN discovery for Wi-Fi link play (v2.0 M3): the host advertises {name, port}
// and the joiner browses to get a live list of reachable hosts, so nobody has to
// type an IP. Two mechanisms run together and are merged into one stream:
//
//   1. Android NSD (mDNS) over a platform channel (android/.../NsdHelper.kt).
//   2. A pure-Dart UDP broadcast beacon (this file).
//
// Why both: many consumer routers filter mDNS MULTICAST (224.0.0.251) between
// wireless clients, so NSD finds nothing even though the two phones CAN reach each
// other over normal unicast TCP (that's the symptom: "Searching for hosts…" forever
// but the manual Host-IP path connects fine). Directed/limited UDP BROADCAST usually
// traverses those routers, so the beacon recovers auto-discovery there. (True AP
// client-isolation blocks everything — that's the hotspot/manual-IP case.)
//
// Broadcast reception on Android needs a WifiManager multicast lock; NsdHelper
// already acquires one for the whole discovery window (startDiscovery/stopDiscovery),
// which also lets this Dart UDP listener receive broadcast frames — so no extra
// native code is needed. Manual-IP entry stays as the final fallback. No-op (empty
// results) on platforms that wire neither path, so callers never need a check.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

/// Returns this device's private LAN IPv4 (for showing "friend can join by IP: …"
/// on the host screen), or null if none is found.
Future<String?> localWifiIp() async {
  try {
    final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    for (final ni in ifaces) {
      for (final a in ni.addresses) {
        if (_isPrivateV4(a.address)) return a.address;
      }
    }
  } catch (_) {}
  return null;
}

bool _isPrivateV4(String ip) {
  if (ip.startsWith('192.168.') || ip.startsWith('10.')) return true;
  // 172.16.0.0 – 172.31.255.255
  if (ip.startsWith('172.')) {
    final second = int.tryParse(ip.split('.').elementAt(1));
    return second != null && second >= 16 && second <= 31;
  }
  return false;
}

class WifiDiscovery {
  static const _method = MethodChannel('gba/nsd');
  static const _events = EventChannel('gba/nsd_events');

  // UDP beacon port (one below the link port 47900; save-sync uses 47901). The
  // beacon payload is "GBAP1|<linkPort>|<name>" — the joiner reads the sender's IP
  // from the datagram, so no address travels in the body.
  static const int _udpPort = 47899;
  static const Duration _beaconEvery = Duration(milliseconds: 1500);
  static const Duration _udpStale = Duration(seconds: 6);

  StreamSubscription<dynamic>? _sub;
  final _nsd = <String, DiscoveredHost>{}; // NSD-discovered, keyed by service name
  final _udp = <String, _Seen>{}; // UDP-discovered, keyed by beacon name
  final _controller = StreamController<List<DiscoveredHost>>.broadcast();

  // Host side (beacon sender).
  RawDatagramSocket? _beaconSock;
  Timer? _beaconTimer;
  List<InternetAddress> _beaconTargets = const [];
  List<int>? _beaconPayload;

  // Joiner side (beacon listener + staleness sweep).
  RawDatagramSocket? _listenSock;
  Timer? _sweepTimer;

  /// Advertise this device as a joinable host. Safe to call again (re-registers).
  Future<void> advertise({required String name, required int port}) async {
    try {
      await _method.invokeMethod<void>('advertise', {'name': name, 'port': port});
    } on MissingPluginException {
      // Platform without the channel: NSD is a no-op; the UDP beacon below still runs.
    } on PlatformException {
      // Advertising unavailable: the manual-IP path still works.
    }
    await _startBeacon(name, port);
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
    _stopBeacon();
  }

  /// Start browsing for hosts. The returned stream emits the full current list
  /// each time a host appears or disappears (starts with an empty list).
  Stream<List<DiscoveredHost>> discover() {
    _nsd.clear();
    _udp.clear();
    _sub ??= _events.receiveBroadcastStream().listen(_onEvent, onError: (_) {});
    try {
      _method.invokeMethod<void>('startDiscovery');
    } on MissingPluginException {
      // no channel: NSD stays empty; the UDP listener below can still find hosts.
    } on PlatformException {
      // ignore
    }
    _startUdpListener();
    scheduleMicrotask(() => _emit());
    return _controller.stream;
  }

  /// Stop browsing and clear the discovered list.
  Future<void> stopDiscovery() async {
    await _sub?.cancel();
    _sub = null;
    _nsd.clear();
    _udp.clear();
    _stopUdpListener();
    try {
      await _method.invokeMethod<void>('stopDiscovery');
    } on MissingPluginException {
      // no-op
    } on PlatformException {
      // no-op
    }
    _emit();
  }

  // --- NSD events -----------------------------------------------------------

  void _onEvent(dynamic raw) {
    if (raw is! Map) return;
    final event = raw['event'];
    final name = raw['name'] as String?;
    if (name == null) return;
    if (event == 'resolved') {
      final host = raw['host'] as String?;
      final port = raw['port'] as int?;
      if (host == null || port == null || port == 0) return;
      _nsd[name] = DiscoveredHost(name, host, port);
    } else if (event == 'lost') {
      _nsd.remove(name);
    } else {
      return;
    }
    _emit();
  }

  // --- UDP beacon (host) ----------------------------------------------------

  Future<void> _startBeacon(String name, int port) async {
    _stopBeacon();
    _beaconPayload = utf8.encode('GBAP1|$port|$name');
    _beaconTargets = await _broadcastTargets();
    try {
      final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.broadcastEnabled = true;
      _beaconSock = sock;
      _sendBeacon();
      _beaconTimer = Timer.periodic(_beaconEvery, (_) => _sendBeacon());
    } catch (_) {
      // UDP unavailable (e.g. no network): NSD / manual IP still work.
    }
  }

  void _sendBeacon() {
    final sock = _beaconSock, payload = _beaconPayload;
    if (sock == null || payload == null) return;
    for (final addr in _beaconTargets) {
      try {
        sock.send(payload, addr, _udpPort);
      } catch (_) {}
    }
  }

  void _stopBeacon() {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _beaconSock?.close();
    _beaconSock = null;
    _beaconPayload = null;
  }

  /// Limited broadcast plus each interface's /24-directed broadcast. Dart exposes
  /// no netmask, so assume the common /24; home LANs are almost always /24, and
  /// the limited 255.255.255.255 covers the rest within the subnet.
  Future<List<InternetAddress>> _broadcastTargets() async {
    final targets = <InternetAddress>[];
    final limited = InternetAddress.tryParse('255.255.255.255');
    if (limited != null) targets.add(limited);
    try {
      final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      for (final ni in ifaces) {
        for (final a in ni.addresses) {
          final parts = a.address.split('.');
          if (parts.length == 4) {
            final b = InternetAddress.tryParse('${parts[0]}.${parts[1]}.${parts[2]}.255');
            if (b != null) targets.add(b);
          }
        }
      }
    } catch (_) {}
    return targets;
  }

  // --- UDP beacon (joiner) --------------------------------------------------

  Future<void> _startUdpListener() async {
    _stopUdpListener();
    try {
      final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, _udpPort,
          reuseAddress: true);
      sock.broadcastEnabled = true;
      _listenSock = sock;
      sock.listen((e) {
        if (e != RawSocketEvent.read) return;
        final dg = sock.receive();
        if (dg != null) _onBeacon(dg.address.address, dg.data);
      });
      // Expire hosts that stopped beaconing (UDP has no explicit "lost").
      _sweepTimer = Timer.periodic(const Duration(seconds: 2), (_) => _sweepUdp());
    } catch (_) {
      // Port busy / no network: NSD and manual IP still work.
    }
  }

  void _onBeacon(String fromIp, List<int> data) {
    String s;
    try {
      s = utf8.decode(data);
    } catch (_) {
      return;
    }
    if (!s.startsWith('GBAP1|')) return;
    final parts = s.split('|');
    if (parts.length < 3) return;
    final port = int.tryParse(parts[1]);
    if (port == null || port == 0) return;
    // The name is everything after the port; it can't contain '|' (service names don't).
    final name = parts.sublist(2).join('|');
    _udp[name] = _Seen(DiscoveredHost(name, fromIp, port), DateTime.now());
    _emit();
  }

  void _sweepUdp() {
    final now = DateTime.now();
    final before = _udp.length;
    _udp.removeWhere((_, seen) => now.difference(seen.at) > _udpStale);
    if (_udp.length != before) _emit();
  }

  void _stopUdpListener() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
    _listenSock?.close();
    _listenSock = null;
  }

  // --- merge + emit ---------------------------------------------------------

  /// Emit the union of NSD- and UDP-discovered hosts, deduped by host:port so a
  /// host found by both paths appears once.
  void _emit() {
    if (_controller.isClosed) return;
    final merged = <String, DiscoveredHost>{};
    for (final h in _nsd.values) {
      merged['${h.host}:${h.port}'] = h;
    }
    for (final s in _udp.values) {
      merged['${s.host.host}:${s.host.port}'] = s.host;
    }
    _controller.add(List.unmodifiable(merged.values));
  }

  Future<void> dispose() async {
    await stopDiscovery();
    await stopAdvertise();
    await _controller.close();
  }
}

class _Seen {
  _Seen(this.host, this.at);
  final DiscoveredHost host;
  final DateTime at;
}
