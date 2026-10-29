// M3: the pure sensor->GBA mappings, verified against mGBA's own frontends.

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/input/cartridge_sensors.dart';

void main() {
  group('tiltUnits (accelerometer m/s^2 -> mGBA fixed point)', () {
    test('1 m/s^2 maps to -0x2000000 (scales m/s^2, not g)', () {
      expect(tiltUnits(1.0, 1.0), -33554432); // -0x2000000
    });

    test('~78 units of deflection per g after mGBA\'s >>22', () {
      // gpio.c computes tilt as 0x3A0 - (readTiltX >> 22).
      final v = tiltUnits(9.80665, 1.0); // 1 g
      expect(v, (9.80665 * -33554432.0).round());
      expect(v >> 22, inInclusiveRange(-80, -76)); // ~-78
    });

    test('sensitivity scales the result linearly', () {
      expect(tiltUnits(1.0, 2.0), -2 * 33554432);
      expect(tiltUnits(1.0, 0.5), (-33554432 * 0.5).round());
    });

    test('clamps to int32 on a hard shake', () {
      expect(tiltUnits(1000.0, 3.0), -2147483648); // negative overflow -> int32 min
      expect(tiltUnits(-1000.0, 3.0), 2147483647); // positive overflow -> int32 max
    });

    test('zero delta -> zero', () => expect(tiltUnits(0, 1.0), 0));
  });

  group('solarLevelToLuminance (mGBA GBA_LUX_LEVELS table)', () {
    test('level 0 is darkest (0xFF)', () {
      expect(solarLevelToLuminance(0), 0xFF);
    });

    test('matches 0xFF - GBA_LUX_LEVELS[level-1]', () {
      expect(solarLevelToLuminance(1), 0xFF - 5);
      expect(solarLevelToLuminance(5), 0xFF - 42);
      expect(solarLevelToLuminance(10), 0xFF - 183); // 72 = brightest
    });

    test('brighter level gives a lower (brighter) luminance byte', () {
      expect(solarLevelToLuminance(10), lessThan(solarLevelToLuminance(1)));
    });

    test('clamps out-of-range levels', () {
      expect(solarLevelToLuminance(-3), 0xFF);
      expect(solarLevelToLuminance(99), 0xFF - 183);
    });
  });

  group('luxToSolarLevel (log scale)', () {
    test('dark / dim indoors -> 0', () {
      expect(luxToSolarLevel(0), 0);
      expect(luxToSolarLevel(10), 0);
      expect(luxToSolarLevel(50), 0);
    });

    test('~1,000 lx -> ~5', () {
      expect(luxToSolarLevel(1000), inInclusiveRange(4, 6));
    });

    test('bright sun (>=30,000 lx) -> 10', () {
      expect(luxToSolarLevel(30000), 10);
      expect(luxToSolarLevel(100000), 10);
    });

    test('is monotonic non-decreasing in lux', () {
      var prev = -1;
      for (final lux in [0, 60, 200, 500, 1000, 5000, 15000, 30000, 80000]) {
        final level = luxToSolarLevel(lux.toDouble());
        expect(level, greaterThanOrEqualTo(prev));
        prev = level;
      }
    });
  });
}
