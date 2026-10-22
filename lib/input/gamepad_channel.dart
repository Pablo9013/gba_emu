// Bridges the Android input EventChannel (see MainActivity.kt) to a stream of
// normalised [RawInputEvent]s. Key events pass through directly; analog/hat
// axes are reduced to discrete direction press/release with hysteresis so a
// resting stick doesn't chatter. No-op off Android (controllers are Android-only
// for now; iOS adds its own path later).

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'controller_profile.dart';
import 'input_router.dart';

class GamepadChannel {
  static const EventChannel _channel = EventChannel('gba_emu/input');

  // A direction engages at >= 0.6 and releases below 0.4 (hysteresis).
  static const double _pressAt = 0.6;
  static const double _releaseAt = 0.4;

  final StreamController<RawInputEvent> _out = StreamController.broadcast();
  final Map<String, int> _axisSign = {}; // "device/axis" -> -1/0/+1
  StreamSubscription<dynamic>? _sub;

  Stream<RawInputEvent> get events => _out.stream;

  void start() {
    if (!Platform.isAndroid) return;
    _sub ??= _channel.receiveBroadcastStream().listen(_onRaw, onError: (_) {});
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
    _out.close();
  }

  void _onRaw(dynamic data) {
    final map = (data as Map).cast<String, dynamic>();
    final device = map['device'] as String? ?? 'unknown';
    final kind = map['kind'] as String?;
    final code = (map['code'] as num).toInt();
    final value = (map['value'] as num).toDouble();

    if (kind == 'key') {
      _out.add(RawInputEvent(
          device: device, trigger: KeyTrigger(code), pressed: value > 0.5));
      return;
    }
    if (kind != 'axis') return;

    // Reduce a continuous axis to a signed direction with hysteresis.
    final key = '$device/$code';
    final prev = _axisSign[key] ?? 0;
    var next = prev;
    if (value >= _pressAt) {
      next = 1;
    } else if (value <= -_pressAt) {
      next = -1;
    } else if (value.abs() <= _releaseAt) {
      next = 0;
    }
    if (next == prev) return;

    if (prev != 0) {
      _out.add(RawInputEvent(
          device: device, trigger: AxisTrigger(code, prev), pressed: false));
    }
    if (next != 0) {
      _out.add(RawInputEvent(
          device: device, trigger: AxisTrigger(code, next), pressed: true));
    }
    _axisSign[key] = next;
  }
}
