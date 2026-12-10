// Dart wrapper over the Android BluetoothLinkTest helper (platform channel
// `gba/bt_linktest`) — the BT0 measurement gate (docs/link-protocol.md §15).
//
// Measurement only: it pings a tiny packet back and forth over an RFCOMM channel
// between two paired phones to measure round-trip time, so we can project the link
// speed before building a real Bluetooth transport (BT1). It does not touch the
// emulator or the native link. Android only; a no-op elsewhere.

import 'dart:io';

import 'package:flutter/services.dart';

/// Connection state reported by the native side.
enum BtState { idle, connecting, running, error }

/// A paired Bluetooth device the user can join.
class BtDevice {
  const BtDevice(this.name, this.address);
  final String name;
  final String address;
}

/// A snapshot of the RTT measurement.
class BtStats {
  const BtStats({
    required this.state,
    required this.error,
    required this.partner,
    required this.count,
    required this.median,
    required this.p95,
    required this.max,
  });
  final BtState state;
  final String error;
  final String partner;
  final int count;
  final int median; // ms, -1 until the first sample
  final int p95;
  final int max;

  static const idle = BtStats(
      state: BtState.idle, error: '', partner: '', count: 0, median: -1, p95: -1, max: -1);
}

class BtLinkTest {
  static const _ch = MethodChannel('gba/bt_linktest');

  bool get _android => Platform.isAndroid;

  /// (supported, enabled) — whether the device has Bluetooth and it's on.
  Future<({bool supported, bool enabled})> available() async {
    if (!_android) return (supported: false, enabled: false);
    final m = await _ch.invokeMapMethod<String, dynamic>('available') ?? const {};
    return (supported: m['supported'] == true, enabled: m['enabled'] == true);
  }

  /// Paired devices the user can join (empty if the permission isn't granted yet).
  Future<List<BtDevice>> paired() async {
    if (!_android) return const [];
    final list = await _ch.invokeListMethod<Map<dynamic, dynamic>>('paired') ?? const [];
    return [
      for (final d in list) BtDevice('${d['name'] ?? ''}', '${d['address'] ?? ''}'),
    ];
  }

  Future<void> startHost() => _android ? _ch.invokeMethod('startHost') : Future.value();
  Future<void> startGuest(String address) =>
      _android ? _ch.invokeMethod('startGuest', {'address': address}) : Future.value();
  Future<void> stop() => _android ? _ch.invokeMethod('stop') : Future.value();

  Future<BtStats> stats() async {
    if (!_android) return BtStats.idle;
    final m = await _ch.invokeMapMethod<String, dynamic>('stats') ?? const {};
    return BtStats(
      state: BtState.values[(m['state'] as int?) ?? 0],
      error: '${m['error'] ?? ''}',
      partner: '${m['partner'] ?? ''}',
      count: ((m['count'] as num?) ?? 0).toInt(),
      median: ((m['median'] as num?) ?? -1).toInt(),
      p95: ((m['p95'] as num?) ?? -1).toInt(),
      max: ((m['max'] as num?) ?? -1).toInt(),
    );
  }
}
