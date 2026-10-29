// Drives the cartridge hardware (M3) from the phone's sensors:
//   - accelerometer -> tilt cartridges (Yoshi — Universal Gravitation)
//   - gyroscope     -> gyro cartridges (WarioWare: Twisted!)
//   - ambient light -> solar sensor (Boktai), or a manual slider
//   - rumble amplitude -> the phone's vibration motor
//
// Sensor values arrive on an Android EventChannel; rumble goes out on a
// MethodChannel (see MainActivity.kt). All device-only — a no-op elsewhere.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Orientation;

import '../emulator/gba_core.dart';

class CartridgeSensors {
  CartridgeSensors(this._core, this.hardware);

  final GbaCore _core;
  final CartridgeHardware hardware;

  static const EventChannel _sensorChannel = EventChannel('gba_emu/sensors');
  static const MethodChannel _rumbleChannel = MethodChannel('gba_emu/rumble');

  // mGBA tilt fixed-point per 1 g of acceleration (matches mGBA's own scaling).
  static const double _gravity = 9.80665;
  static const double _tiltPerG = -33554432.0; // -0x2000000, mGBA tilt units / g
  // Gyro: rad/s -> mGBA fixed-point. Tuned by feel; see the on-device checklist.
  static const double _gyroScale = 1.0e9;

  StreamSubscription<dynamic>? _sub;
  bool _rumbleEnabled = true;
  Orientation _orientation = Orientation.portrait;

  // Recenter baselines: the accel reading (per axis) treated as "level", and a
  // resting gyro bias to subtract.
  double _biasX = 0, _biasY = 0, _gyroBias = 0;
  double _lastAccelX = 0, _lastAccelY = 0;

  // Manual solar override from the in-game slider: 0 (dark) .. 1 (full sun), or
  // null to follow the ambient-light sensor.
  double? _manualSolar;

  // Rumble throttling: resend the same amplitude periodically so the native
  // one-shot sustains, and send immediately when it changes.
  int _lastRumbleSent = -1;
  DateTime _lastRumbleAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool get _wantsSensors =>
      Platform.isAndroid && (hardware.hasMotion || hardware.hasSolar);

  void start({required bool rumbleEnabled, required Orientation orientation}) {
    _rumbleEnabled = rumbleEnabled;
    _orientation = orientation;
    if (_wantsSensors) {
      _sub = _sensorChannel.receiveBroadcastStream().listen(_onSensor,
          onError: (_) {} /* sensor unavailable: leave inputs at neutral */);
    }
  }

  void setRumbleEnabled(bool on) {
    _rumbleEnabled = on;
    if (!on) _sendRumble(0);
  }

  void setOrientation(Orientation o) => _orientation = o;

  /// Treat the current pose as "level" (tilt) and current rotation as zero drift
  /// (gyro). Exposed as the in-game menu's "Recenter".
  void recenter() {
    _biasX = _lastAccelX;
    _biasY = _lastAccelY;
    _gyroBias = 0; // next gyro sample re-seeds via _onSensor
    _core.setTilt(0, 0);
    _core.setGyro(0);
  }

  /// Manual solar level 0 (dark) .. 1 (full sun); null returns control to the
  /// ambient-light sensor.
  void setManualSolar(double? value01) {
    _manualSolar = value01;
    if (value01 != null) {
      _core.setLuminance(((1.0 - value01) * 255).round().clamp(0, 255));
    }
  }

  void _onSensor(dynamic event) {
    if (event is! Map) return;
    switch (event['type']) {
      case 'accel':
        if (!hardware.hasTilt) return;
        _onAccel((event['x'] as num).toDouble(), (event['y'] as num).toDouble(),
            (event['z'] as num).toDouble());
      case 'gyro':
        if (!hardware.hasGyro) return;
        _onGyro((event['z'] as num).toDouble());
      case 'light':
        if (!hardware.hasSolar || _manualSolar != null) return;
        _onLight((event['lux'] as num).toDouble());
    }
  }

  void _onAccel(double x, double y, double z) {
    // Map device axes to GBA tilt X (roll) / Y (pitch). In landscape the phone's
    // X/Y are swapped relative to the game's.
    final double ax, ay;
    if (_orientation == Orientation.landscape) {
      ax = y;
      ay = -x;
    } else {
      ax = x;
      ay = y;
    }
    _lastAccelX = ax;
    _lastAccelY = ay;
    final tiltX = ((ax - _biasX) / _gravity * _tiltPerG).round();
    final tiltY = ((ay - _biasY) / _gravity * _tiltPerG).round();
    _core.setTilt(tiltX, tiltY);
  }

  void _onGyro(double z) {
    // Rotation about the screen-normal (Z) axis — the same twist axis in both
    // orientations, so no axis swap is needed.
    _core.setGyro(((z - _gyroBias) * _gyroScale).round());
  }

  void _onLight(double lux) {
    // GBA luminance: 0 = full brightness .. 255 = darkness. Bright daylight is
    // thousands of lux; indoors rarely charges a solar game (use the slider).
    final bright = (lux / 40).clamp(0, 255).toDouble();
    _core.setLuminance((255 - bright).round().clamp(0, 255));
  }

  /// Poll the running game's rumble request and drive the motor. Call once per
  /// frame from the display loop.
  void pollRumble() {
    if (!Platform.isAndroid || !hardware.hasRumble) return;
    final amp = _rumbleEnabled ? _core.rumbleAmplitude : 0;
    final now = DateTime.now();
    final changed = amp != _lastRumbleSent;
    final stale = amp > 0 && now.difference(_lastRumbleAt).inMilliseconds >= 120;
    if (changed || stale) _sendRumble(amp);
  }

  void _sendRumble(int amplitude) {
    _lastRumbleSent = amplitude;
    _lastRumbleAt = DateTime.now();
    _rumbleChannel.invokeMethod<void>('set', amplitude).catchError((_) {});
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
    _sendRumble(0);
  }
}
