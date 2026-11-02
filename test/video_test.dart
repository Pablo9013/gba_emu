// M4 video options: integer-scale geometry and settings persistence.

import 'package:flutter/widgets.dart' show Rect, Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/ui/gamepad_layout.dart';
import 'package:gba_emu/ui/video.dart';

void main() {
  group('integerScaleRect', () {
    test('1x when the region is just over one GBA screen, centred', () {
      final r = integerScaleRect(const Size(300, 200));
      expect(r.width, 240);
      expect(r.height, 160);
      expect(r.left, (300 - 240) / 2);
      expect(r.top, (200 - 160) / 2);
    });

    test('2x with 2x+ room, centred', () {
      final r = integerScaleRect(const Size(500, 360));
      expect(r.width, 480);
      expect(r.height, 320);
      expect(r.left, (500 - 480) / 2);
      expect(r.top, (360 - 320) / 2);
    });

    test('limited by the shorter dimension', () {
      final r = integerScaleRect(const Size(1000, 330)); // height caps at 2x
      expect(r.width, 480);
      expect(r.height, 320);
    });

    test('portrait region -> 1x, landscape region -> 2x', () {
      final portrait = integerScaleRect(const Size(412, 274));
      expect(portrait.width, 240);
      expect(portrait.height, 160);
      final landscape = integerScaleRect(const Size(915, 412));
      expect(landscape.width, 480);
      expect(landscape.height, 320);
    });

    test('never smaller than 1x even in a tiny region', () {
      final r = integerScaleRect(const Size(100, 80));
      expect(r.width, 240);
      expect(r.height, 160);
    });

    test('exact multiple fills with no offset', () {
      final r = integerScaleRect(const Size(720, 480)); // exactly 3x
      expect(r, const Rect.fromLTWH(0, 0, 720, 480));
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
