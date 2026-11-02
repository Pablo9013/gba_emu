// M4 video options: integer-scale geometry and settings persistence.

import 'package:flutter/widgets.dart' show Rect, Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/ui/gamepad_layout.dart';
import 'package:gba_emu/ui/video.dart';

void main() {
  group('integerScaleRect at dpr 1.0 (logical == physical)', () {
    test('1x when the region is just over one GBA screen, centred', () {
      final r = integerScaleRect(const Size(300, 200), 1.0);
      expect(r.width, 240);
      expect(r.height, 160);
      expect(r.left, (300 - 240) / 2);
      expect(r.top, (200 - 160) / 2);
    });

    test('2x with 2x+ room; limited by the shorter dimension', () {
      expect(integerScaleRect(const Size(500, 360), 1.0).width, 480);
      expect(integerScaleRect(const Size(1000, 330), 1.0).height, 320); // caps at 2x
    });

    test('never smaller than 1x even in a tiny region', () {
      final r = integerScaleRect(const Size(100, 80), 1.0);
      expect(r.width, 240);
      expect(r.height, 160);
    });

    test('exact multiple fills with no offset', () {
      expect(integerScaleRect(const Size(720, 480), 1.0),
          const Rect.fromLTWH(0, 0, 720, 480)); // 3x
    });
  });

  group('integerScaleRect works in PHYSICAL pixels (the real-phone case)', () {
    test('~412dp / 1080px portrait at dpr 2.625 -> 4x (960px), not 1x', () {
      // Game region ~412 x 274 dp; 412*2.625 ~= 1081 physical px wide.
      final r = integerScaleRect(const Size(412, 274), 2.625);
      expect((r.width * 2.625).round(), 960); // 4 * 240
      expect((r.height * 2.625).round(), 640); // 4 * 160
      // Nowhere near the 1x (240px) a logical-pixel version would give.
      expect(r.width, greaterThan(300)); // ~365 dp
    });

    test('dpr 3.0 picks a 5x multiple (1200px) for the same region', () {
      final r = integerScaleRect(const Size(412, 274), 3.0);
      expect((r.width * 3.0).round(), 1200); // 5 * 240
      expect((r.height * 3.0).round(), 800); // 5 * 160
    });

    test('the drawn size is an exact integer multiple in physical pixels', () {
      for (final dpr in [2.0, 2.625, 3.0]) {
        final r = integerScaleRect(const Size(412, 274), dpr);
        final wPhys = (r.width * dpr).round();
        final hPhys = (r.height * dpr).round();
        expect(wPhys % 240, 0);
        expect(hPhys % 160, 0);
        expect(wPhys ~/ 240, hPhys ~/ 160); // same multiple both axes
      }
    });
  });

  group('physical-pixel snapping (anti-shimmer)', () {
    test('snapRectToPhysical lands every edge on a whole physical pixel', () {
      final r = snapRectToPhysical(const Rect.fromLTWH(10.3, 20.7, 100.4, 50.1), 2.0);
      for (final v in [r.left, r.top, r.right, r.bottom]) {
        expect((v * 2.0) % 1.0, closeTo(0, 1e-9));
      }
    });

    test('videoDrawRect(fit) snaps the region; (integer) is a 4x multiple', () {
      const region = Rect.fromLTWH(3.4, 10.1, 412, 274);
      final fit = videoDrawRect(region, 2.625, VideoScaling.fit);
      expect((fit.left * 2.625) % 1.0, closeTo(0, 1e-6));
      expect((fit.width * 2.625) % 1.0, closeTo(0, 1e-6));
      final integer = videoDrawRect(region, 2.625, VideoScaling.integer);
      expect((integer.width * 2.625).round(), 960);
      expect((integer.left * 2.625) % 1.0, closeTo(0, 1e-6));
    });
  });

  group('video settings persistence', () {
    test('round-trips through JSON', () {
      final s = LayoutSettings(
        videoScaling: VideoScaling.integer,
        videoFilter: VideoFilter.scanlines,
        filterIntensity: 0.7,
        colorCorrection: true,
      );
      final back = LayoutSettings.fromJson(s.toJson());
      expect(back.videoScaling, VideoScaling.integer);
      expect(back.videoFilter, VideoFilter.scanlines);
      expect(back.filterIntensity, closeTo(0.7, 1e-9));
      expect(back.colorCorrection, isTrue);
    });

    test('defaults when the keys are absent', () {
      final back = LayoutSettings.fromJson({'version': 4});
      expect(back.videoScaling, VideoScaling.fit);
      expect(back.videoFilter, VideoFilter.sharp);
      expect(back.filterIntensity, 0.5);
      expect(back.colorCorrection, isFalse);
    });

    test('byName tolerates unknown / null', () {
      expect(VideoScaling.byName('nonsense'), VideoScaling.fit);
      expect(VideoFilter.byName(null), VideoFilter.sharp);
    });
  });

  test('gbaColorMatrix is a 4x5 colour matrix', () {
    expect(gbaColorMatrix.length, 20);
  });
}
