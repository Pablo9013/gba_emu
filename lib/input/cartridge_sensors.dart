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
import 'dart:math' show log;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Orientation;

import '../emulator/gba_core.dart';

// --- Pure sensor->GBA mappings (unit-tested; match mGBA's own frontends) -----

/// mGBA's 10-step solar brightness table (GBA_LUX_LEVELS, gpio.c). Index i is
/// brightness level i+1.
const List<int> kGbaLuxLevels = [5, 11, 18, 27, 42, 62, 84, 109, 139, 183];

/// The GBA solar-sensor luminance byte for a brightness [level] 0..10
/// (0 = darkest, 10 = brightest). Matches mGBA: 0xFF for level 0, else
/// 0xFF - GBA_LUX_LEVELS[level-1] (lower byte = brighter).
int solarLevelToLuminance(int level) {
  final l = level.clamp(0, 10);
  return l == 0 ? 0xFF : 0xFF - kGbaLuxLevels[l - 1];
}

/// Maps an ambient-light reading in lux to a 0..10 brightness level on a log
/// scale: <=50 lx -> 0, ~1,000 lx -> 5, >=30,000 lx -> 10.
int luxToSolarLevel(double lux) {
  if (lux <= 50) return 0;
  const double lo = 50, hi = 30000;
  final t = (log(lux) - log(lo)) / (log(hi) - log(lo));
  return (t * 10).round().clamp(0, 10);
}

/// mGBA tilt fixed-point for an accelerometer delta in **m/s²** (not g),
/// matching mGBA's frontends: accel * -0x2000000 (gpio.c then does
/// `0x3A0 - (x >> 22)`, ~78 units per g). Scaled by [sensitivity], clamped to
/// int32 so a hard shake can't overflow.
int tiltUnits(double deltaMetersPerSecSq, double sensitivity) {
  final v = deltaMetersPerSecSq * -33554432.0 * sensitivity; // -0x2000000
  if (v >= 2147483647.0) return 2147483647;
  if (v <= -2147483648.0) return -2147483648;
  return v.round();
}

class CartridgeSensors {
  CartridgeSensors(this._core, this.hardware);

  final GbaCore _core;
  final CartridgeHardware hardware;

  static const EventChannel _sensorChannel = EventChannel('gba_emu/sensors');
  static const MethodChannel _rumbleChannel = MethodChannel('gba_emu/rumble');

  // Gyro: rad/s -> mGBA fixed-point, before the user sensitivity multiplier.
  static const double _gyroScale = 1.0e9;

  StreamSubscription<dynamic>? _sub;
  bool _rumbleEnabled = true;
  Orientation _orientation = Orientation.portrait;

  // User sensitivity multipliers (1.0 = the base scaling); see the in-game menu.
  double _tiltSensitivity = 1.0;
  double _gyroSensitivity = 1.0;

  // Recenter baselines: the accel reading (per axis) treated as "level", and a
  // resting gyro bias to subtract.
  double _biasX = 0, _biasY = 0, _gyroBias = 0;
  double _lastAccelX = 0, _lastAccelY = 0;

  // Manual solar override from the in-game slider: a brightness level 0..10, or
  // null to follow the ambient-light sensor.
  int? _manualSolarLevel;

  // Rumble throttling: resend the same amplitude periodically so the native
  // one-shot sustains, and send immediately when it changes.
  int _lastRumbleSent = -1;
  DateTime _lastRumbleAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool get _wantsSensors =>
      Platform.isAndroid && (hardware.hasMotion || hardware.hasSolar);

  void start({
    required bool rumbleEnabled,
    required Orientation orientation,
    double tiltSensitivity = 1.0,
    double gyroSensitivity = 1.0,
  }) {
    _rumbleEnabled = rumbleEnabled;
    _orientation = orientation;
    _tiltSensitivity = tiltSensitivity;
    _gyroSensitivity = gyroSensitivity;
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
  void setTiltSensitivity(double v) => _tiltSensitivity = v;
  void setGyroSensitivity(double v) => _gyroSensitivity = v;

  /// Treat the current pose as "level" (tilt) and current rotation as zero drift
  /// (gyro). Exposed as the in-game menu's "Recenter".
  void recenter() {
    _biasX = _lastAccelX;
    _biasY = _lastAccelY;
    _gyroBias = 0; // next gyro sample re-seeds via _onSensor
    _core.setTilt(0, 0);
    _core.setGyro(0);
  }

  /// Manual solar brightness level 0 (dark) .. 10 (full sun), using mGBA's lux
  /// steps; null returns control to the ambient-light sensor.
  void setManualSolar(int? level) {
    _manualSolarLevel = level;
    if (level != null) _core.setLuminance(solarLevelToLuminance(level));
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
        if (!hardware.hasSolar || _manualSolarLevel != null) return;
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
    // Raw m/s² delta from the recenter pose — mGBA scales m/s², not g.
    _core.setTilt(tiltUnits(ax - _biasX, _tiltSensitivity),
        tiltUnits(ay - _biasY, _tiltSensitivity));
  }

  void _onGyro(double z) {
    // Rotation about the screen-normal (Z) axis — the same twist axis in both
    // orientations, so no axis swap is needed.
    _core.setGyro(((z - _gyroBias) * _gyroScale * _gyroSensitivity).round());
  }

  void _onLight(double lux) {
    _core.setLuminance(solarLevelToLuminance(luxToSolarLevel(lux)));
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
