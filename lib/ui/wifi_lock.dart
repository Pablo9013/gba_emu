// Wi-Fi low-latency lock (v2.0 M2, docs/link-protocol.md §8c).
//
// While a network link session is active, hold Android's WifiManager.WifiLock in
// WIFI_MODE_FULL_LOW_LATENCY (API 29+, falling back to WIFI_MODE_FULL_HIGH_PERF)
// so the radio stays out of power-save — power-save adds 10–200 ms bursts to
// Wi-Fi RTT. Pure latency reduction; it never changes what a transfer resolves to.
//
// Implemented on Android via a MethodChannel to MainActivity; a no-op (silently)
// on other platforms or if the host app hasn't wired the channel.

import 'package:flutter/services.dart';

class WifiLock {
  static const _channel = MethodChannel('gba/wifi_lock');
  bool _held = false;

  /// Acquire the lock for the duration of a link session. Safe to call twice.
  Future<void> acquire() async {
    if (_held) return;
    try {
      await _channel.invokeMethod<void>('acquire');
      _held = true;
    } on MissingPluginException {
      // Platform without the channel (desktop/iOS, or not wired yet): no-op.
    } on PlatformException {
      // Lock unavailable on this device: proceed without it.
    }
  }

  /// Release the lock when the session ends. Safe to call when not held.
  Future<void> release() async {
    if (!_held) return;
    _held = false;
    try {
      await _channel.invokeMethod<void>('release');
    } on MissingPluginException {
      // no-op
    } on PlatformException {
      // no-op
    }
  }
}
