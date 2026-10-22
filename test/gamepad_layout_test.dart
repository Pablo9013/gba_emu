import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/ui/gamepad_layout.dart';

const double aspectValue = 240.0 / 160.0;

class _MemStore implements LayoutStore {
  String? data;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> write(String d) async => data = d;
}

class _Dev {
  const _Dev(this.name, this.size, this.safe);
  final String name;
  final Size size;
  final EdgeInsets safe;
}

// Devices in portrait (logical px) with realistic safe-area insets.
const portraitDevices = [
  _Dev('small phone', Size(360, 640), EdgeInsets.only(bottom: 48)),
  _Dev('typical phone', Size(412, 915), EdgeInsets.only(bottom: 24)),
  _Dev('tall phone cutout', Size(393, 873), EdgeInsets.only(top: 40, bottom: 24)),
  _Dev('7in tablet', Size(600, 960), EdgeInsets.only(bottom: 24)),
  _Dev('10in tablet', Size(800, 1280), EdgeInsets.only(bottom: 24)),
  _Dev('foldable', Size(700, 840), EdgeInsets.only(bottom: 24)),
];

// Same devices rotated to landscape (gesture/cutout insets on the sides).
const landscapeDevices = [
  _Dev('small phone', Size(640, 360), EdgeInsets.only(left: 16, right: 16, bottom: 16)),
  _Dev('typical phone', Size(915, 412), EdgeInsets.only(left: 24, right: 24, bottom: 16)),
  _Dev('tall phone cutout', Size(873, 393), EdgeInsets.only(left: 40, right: 24, bottom: 16)),
  _Dev('7in tablet', Size(960, 600), EdgeInsets.only(left: 24, right: 24, bottom: 16)),
  _Dev('10in tablet', Size(1280, 800), EdgeInsets.only(left: 24, right: 24, bottom: 16)),
  _Dev('foldable', Size(840, 700), EdgeInsets.only(left: 24, right: 24, bottom: 16)),
];

Rect _usable(Size s, EdgeInsets i) =>
    Rect.fromLTRB(i.left, i.top, s.width - i.right, s.height - i.bottom);

Map<ControlId, Rect> _rects(GamepadLayout l, Size s) =>
    {for (final id in ControlId.values) id: l.controls[id]!.rectIn(s, id.shape)};

void _assertCommonInvariants(GamepadLayout layout, Size size, EdgeInsets safe, String name) {
  final u = _usable(size, safe);
  final rects = _rects(layout, size);
  const eps = 0.6;

  // 1. inside the safe area
  rects.forEach((id, r) {
    expect(r.left, greaterThanOrEqualTo(u.left - eps), reason: '$name $id off left');
    expect(r.top, greaterThanOrEqualTo(u.top - eps), reason: '$name $id off top');
    expect(r.right, lessThanOrEqualTo(u.right + eps), reason: '$name $id off right');
    expect(r.bottom, lessThanOrEqualTo(u.bottom + eps), reason: '$name $id off bottom');
  });

  // 2. no two controls overlap
  const ids = ControlId.values;
  for (var i = 0; i < ids.length; i++) {
    for (var j = i + 1; j < ids.length; j++) {
      expect(rects[ids[i]]!.overlaps(rects[ids[j]]!), isFalse,
          reason: '$name ${ids[i]} overlaps ${ids[j]}');
    }
  }

  // 3. every control >= 48 dp in its smallest dimension
  rects.forEach((id, r) {
    expect(r.shortestSide, greaterThanOrEqualTo(48 - eps), reason: '$name $id too small');
  });
}

void main() {
  group('defaultFor portrait', () {
    for (final d in portraitDevices) {
      test('${d.name} satisfies placement invariants', () {
        final layout =
            GamepadLayout.defaultFor(d.size, d.safe, Orientation.portrait, aspectValue);
        _assertCommonInvariants(layout, d.size, d.safe, 'portrait ${d.name}');
      });
    }
  });

  group('defaultFor landscape', () {
    for (final d in landscapeDevices) {
      test('${d.name} satisfies placement invariants', () {
        final layout =
            GamepadLayout.defaultFor(d.size, d.safe, Orientation.landscape, aspectValue);
        _assertCommonInvariants(layout, d.size, d.safe, 'landscape ${d.name}');
      });

      test('${d.name} keeps controls off the game when columns are wide enough', () {
        final layout =
            GamepadLayout.defaultFor(d.size, d.safe, Orientation.landscape, aspectValue);
        final rects = _rects(layout, d.size);
        final u = _usable(d.size, d.safe);
        final game = GamepadLayout.gameRect(d.size, d.safe, Orientation.landscape, aspectValue);
        final leftColW = game.left - u.left;
        final rightColW = u.right - game.right;
        double maxW(List<ControlId> ids) =>
            ids.map((i) => rects[i]!.width).reduce((a, b) => a > b ? a : b);
        final leftReq = maxW([ControlId.l, ControlId.dpad, ControlId.select, ControlId.fastForward]);
        final rightReq = maxW([ControlId.r, ControlId.a, ControlId.b, ControlId.start, ControlId.menu]);
        if (leftColW >= leftReq && rightColW >= rightReq) {
          rects.forEach((id, r) {
            expect(r.overlaps(game), isFalse,
                reason: 'landscape ${d.name}: $id overlaps the game');
          });
        }
      });
    }
  });

  test('sizes grow from phone to tablet but stay under the physical cap', () {
    double dpadW(Size s, EdgeInsets i) => GamepadLayout
        .defaultFor(s, i, Orientation.portrait, aspectValue)
        .controls[ControlId.dpad]!
        .rectIn(s, ControlShape.dpad)
        .width;

    final phone = dpadW(const Size(412, 915), const EdgeInsets.only(bottom: 24));
    final tablet = dpadW(const Size(800, 1280), const EdgeInsets.only(bottom: 24));
    const capPx = 28 * 160 / 25.4; // 28 mm
    expect(tablet, greaterThan(phone)); // scales up on larger screens
    expect(tablet, lessThanOrEqualTo(capPx + 0.5)); // but capped
  });

  group('auto / custom / reset', () {
    test('defaults are auto and resolve to a generated layout', () {
      final s = LayoutSettings.defaults();
      expect(s.isCustom(Orientation.portrait), isFalse);
      final resolved = s.resolve(Orientation.portrait, const Size(412, 915),
          const EdgeInsets.only(bottom: 24), aspectValue);
      expect(resolved.controls.length, ControlId.values.length);
    });

    test('setCustom marks custom; resetToAuto clears it', () {
      final s = LayoutSettings.defaults();
      s.setCustom(Orientation.portrait, GamepadLayout.legacyPortraitDefault());
      expect(s.isCustom(Orientation.portrait), isTrue);
      s.resetToAuto(Orientation.portrait);
      expect(s.isCustom(Orientation.portrait), isFalse);
    });

    test('a custom layout is clamped into a smaller safe area', () {
      final s = LayoutSettings.defaults();
      // Control pushed off the right edge.
      s.setCustom(Orientation.portrait,
          GamepadLayout({ControlId.a: const ControlSpec(1.2, 0.5, 0.2)}));
      final r = s
          .resolve(Orientation.portrait, const Size(400, 800),
              const EdgeInsets.only(right: 20), aspectValue)
          .controls[ControlId.a]!
          .rectIn(const Size(400, 800), ControlShape.round);
      expect(r.right, lessThanOrEqualTo(400 - 20 + 0.6));
    });
  });

  group('persistence + migration', () {
    test('v2 save/load round-trips auto + custom + flags', () async {
      final store = _MemStore();
      final s = LayoutSettings.defaults()
        ..opacity = 0.7
        ..haptics = false
        ..hideSystemBars = false
        ..setCustom(Orientation.landscape, GamepadLayout.legacyLandscapeDefault());
      await LayoutRepository(store).save(s);

      final loaded = await LayoutRepository(store).load();
      expect(loaded.opacity, 0.7);
      expect(loaded.haptics, false);
      expect(loaded.hideSystemBars, false);
      expect(loaded.isCustom(Orientation.landscape), isTrue);
      expect(loaded.isCustom(Orientation.portrait), isFalse); // stayed auto
    });

    test('v1 untouched defaults migrate to auto', () async {
      final v1 = {
        'portrait': GamepadLayout.legacyPortraitDefault().toJson(),
        'landscape': GamepadLayout.legacyLandscapeDefault().toJson(),
        'opacity': 0.5,
        'haptics': true,
      };
      final store = _MemStore()..data = _encode(v1);
      final loaded = await LayoutRepository(store).load();
      expect(loaded.isCustom(Orientation.portrait), isFalse);
      expect(loaded.isCustom(Orientation.landscape), isFalse);
    });

    test('v1 edited layout migrates to custom', () async {
      final edited = GamepadLayout.legacyPortraitDefault()
        ..controls[ControlId.a] = const ControlSpec(0.1, 0.1, 0.3);
      final v1 = {
        'portrait': edited.toJson(),
        'landscape': GamepadLayout.legacyLandscapeDefault().toJson(),
      };
      final store = _MemStore()..data = _encode(v1);
      final loaded = await LayoutRepository(store).load();
      expect(loaded.isCustom(Orientation.portrait), isTrue);
      expect(loaded.isCustom(Orientation.landscape), isFalse);
    });
  });
}

String _encode(Map<String, dynamic> m) => jsonEncode(m);
