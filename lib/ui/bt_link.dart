// Dart wrapper over the Android BluetoothLink connect flow (BT2), channels
// `gba/bt_link` + `gba/bt_link_events`. Mirrors WifiDiscovery's role for Wi-Fi: it
// handles host/join, discovery, pairing and the 4-digit session code, then hands off to
// the native BT link (GbaCore.linkNetBt) + the Kotlin pump (attach). Android only.

import 'dart:io';

import 'package:flutter/services.dart';

/// A device the user can join (paired, or freshly discovered).
class BtDevice {
  const BtDevice(this.name, this.address, {this.paired = false});
  final String name;
  final String address;
  final bool paired;
}

/// An event from the native connect flow.
class BtLinkEvent {
  const BtLinkEvent(this.type, {this.code, this.remote, this.message, this.device});
  final String type; // found | connected | codeReceived | attached | error
  final String? code;
  final String? remote;
  final String? message;
  final BtDevice? device;
}

class BtLink {
  static const _method = MethodChannel('gba/bt_link');
  static const _events = EventChannel('gba/bt_link_events');

  bool get _android => Platform.isAndroid;

  // One shared broadcast stream — the connect flow and the discovery UI both listen.
  Stream<BtLinkEvent>? _cached;
  Stream<BtLinkEvent> events() {
    if (!_android) return const Stream.empty();
    return _cached ??= _events.receiveBroadcastStream().map((e) {
      final m = (e as Map).cast<String, dynamic>();
      final type = '${m['event']}';
      final dev = (type == 'found')
          ? BtDevice('${m['name'] ?? ''}', '${m['address'] ?? ''}', paired: '${m['paired']}' == '1')
          : null;
      return BtLinkEvent(type,
          code: m['code'] as String?,
          remote: m['remote'] as String?,
          message: m['message'] as String?,
          device: dev);
    }).asBroadcastStream();
  }

  Future<({bool supported, bool enabled})> available() async {
    if (!_android) return (supported: false, enabled: false);
    final m = await _method.invokeMapMethod<String, dynamic>('available') ?? const {};
    return (supported: m['supported'] == true, enabled: m['enabled'] == true);
  }

  /// True if all needed permissions are granted; otherwise requests them (retry after).
  Future<bool> ensurePermissions() async {
    if (!_android) return false;
    return await _method.invokeMethod<bool>('ensurePermissions') ?? false;
  }

  Future<List<BtDevice>> paired() async {
    if (!_android) return const [];
    final list = await _method.invokeListMethod<Map<dynamic, dynamic>>('paired') ?? const [];
    return [for (final d in list) BtDevice('${d['name'] ?? ''}', '${d['address'] ?? ''}', paired: true)];
  }

  Future<void> startDiscovery() => _android ? _method.invokeMethod('startDiscovery') : Future.value();
  Future<void> stopDiscovery() => _android ? _method.invokeMethod('stopDiscovery') : Future.value();

  /// Host: open the RFCOMM server, become discoverable, and send [code] on connect.
  Future<void> host(String code) =>
      _android ? _method.invokeMethod('host', {'code': code}) : Future.value();

  /// Join: connect to [address] (pairing on demand) and read the code.
  Future<void> join(String address) =>
      _android ? _method.invokeMethod('join', {'address': address}) : Future.value();

  /// Save-sync over the connected RFCOMM socket, BEFORE attach (Together needs both consoles'
  /// current saves equalized). [saveA]/[saveB] are file paths (may be missing = no save). Host
  /// sends A then receives B; join the reverse. Completes when the exchange finishes.
  Future<void> exchangeSaves(
          {required bool isHost, String? saveA, String? saveB}) =>
      _android
          ? _method.invokeMethod('exchangeSaves',
              {'isHost': isHost, 'saveA': saveA, 'saveB': saveB})
          : Future.value();

  /// Start pumping the connected socket into the native link (ByteTransport handle).
  Future<void> attach(int handle) =>
      _android ? _method.invokeMethod('attach', {'handle': handle}) : Future.value();

  Future<void> stop() => _android ? _method.invokeMethod('stop') : Future.value();
}
