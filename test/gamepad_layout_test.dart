import 'dart:convert';
import 'dart:math' as math;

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

Map<ControlId, Rect> _hits(GamepadLayout l, Size s) =>
    {for (final id in ControlId.values) id: l.controls[id]!.hitRectIn(s, id.shape)};

Offset _center(GamepadLayout l, Size s, ControlId id) =>
    l.controls[id]!.rectIn(s, id.shape).center;

const double _lpPerMm = 160.0 / 25.4;

double _roundRadius(GamepadLayout l, Size s, ControlId id) =>
    math.max(l.controls[id]!.rectIn(s, id.shape).width, 48) / 2;

// Shortest distance between two axis-aligned rects (0 if they overlap).
double _rectGap(Rect a, Rect b) {
  final dx = math.max(0.0, math.max(a.left - b.right, b.left - a.right));
  final dy = math.max(0.0, math.max(a.top - b.bottom, b.top - a.bottom));
  return math.sqrt(dx * dx + dy * dy);
}

// Shape-aware hit-area overlap: circles for round controls, rects otherwise.
bool _hitOverlap(GamepadLayout l, Size s, ControlId a, ControlId b) {
  const eps = 0.5;
  final roundA = a.shape == ControlShape.round;
  final roundB = b.shape == ControlShape.round;
  final ca = _center(l, s, a), cb = _center(l, s, b);
  if (roundA && roundB) {
    return (ca - cb).distance < _roundRadius(l, s, a) + _roundRadius(l, s, b) - eps;
  }
  if (roundA != roundB) {
    final circle = roundA ? a : b;
    final rectId = roundA ? b : a;
    final c = _center(l, s, circle);
    final rect = l.controls[rectId]!.hitRectIn(s, rectId.shape);
    final closest = Offset(
        c.dx.clamp(rect.left, rect.right), c.dy.clamp(rect.top, rect.bottom));
    return (c - closest).distance < _roundRadius(l, s, circle) - eps;
  }
  return l.controls[a]!.hitRectIn(s, a.shape).overlaps(l.controls[b]!.hitRectIn(s, b.shape));
}

void _assertCommonInvariants(GamepadLayout layout, Size size, EdgeInsets safe, String name) {
  final u = _usable(size, safe);
  final drawn = _rects(layout, size);
  final hits = _hits(layout, size);
  const eps = 0.6;

  // 1. drawn shapes inside the safe area
  drawn.forEach((id, r) {
    expect(r.left, greaterThanOrEqualTo(u.left - eps), reason: '$name $id off left');
    expect(r.top, greaterThanOrEqualTo(u.top - eps), reason: '$name $id off top');
    expect(r.right, lessThanOrEqualTo(u.right + eps), reason: '$name $id off right');
    expect(r.bottom, lessThanOrEqualTo(u.bottom + eps), reason: '$name $id off bottom');
  });

  // 2. no two *hit* areas overlap (circles for round controls)
  const ids = ControlId.values;
  for (var i = 0; i < ids.length; i++) {
    for (var j = i + 1; j < ids.length; j++) {
      expect(_hitOverlap(layout, size, ids[i], ids[j]), isFalse,
          reason: '$name hit ${ids[i]} overlaps ${ids[j]}');
    }
  }

  // 3. every *hit* area is >= 48 dp in its smallest dimension
  hits.forEach((id, r) {
    expect(r.shortestSide, greaterThanOrEqualTo(48 - eps), reason: '$name $id hit too small');
  });
}

// Grouping / alignment design rules.
void _assertDesign(GamepadLayout layout, Size size, EdgeInsets safe, Orientation o,
    String name,
    {bool shouldersAboveCluster = false}) {
  final u = _usable(size, safe);
  final a = _center(layout, size, ControlId.a);
  final b = _center(layout, size, ControlId.b);
  final aR = layout.controls[ControlId.a]!.rectIn(size, ControlShape.round);
  final aDia = aR.shortestSide;

  // A/B: B below-left of A, ~45 degrees, small gap.
  expect(b.dx, lessThan(a.dx), reason: '$name B not left of A');
  expect(b.dy, greaterThan(a.dy), reason: '$name B not below A');
  final angle = math.atan2((b.dy - a.dy).abs(), (a.dx - b.dx).abs()) * 180 / math.pi;
  expect(angle, inInclusiveRange(30, 60), reason: '$name A/B angle $angle');
  final gap = (a - b).distance - aDia; // both diameters equal
  expect(gap, inInclusiveRange(1 * _lpPerMm, 5 * _lpPerMm), reason: '$name A/B gap $gap');

  // D-pad centre and A/B cluster centre on one line, mirrored across the screen.
  final dpad = _center(layout, size, ControlId.dpad);
  final cluster = Offset((a.dx + b.dx) / 2, (a.dy + b.dy) / 2);
  expect((dpad.dy - cluster.dy).abs(), lessThan(2), reason: '$name dpad/cluster not aligned');
  expect(((dpad.dx - u.left) - (u.right - cluster.dx)).abs(), lessThan(2),
      reason: '$name dpad/cluster not mirrored');

  // Secondary controls are drawn smaller than A/B.
  for (final id in [
    ControlId.l,
    ControlId.r,
    ControlId.start,
    ControlId.select,
    ControlId.fastForward,
    ControlId.menu,
  ]) {
    final r = layout.controls[id]!.rectIn(size, id.shape);
    expect(r.shortestSide, lessThan(aDia), reason: '$name $id not smaller than A/B');
  }

  // Fast-forward / menu are not adjacent to A or B.
  for (final sys in [ControlId.fastForward, ControlId.menu]) {
    final s = _center(layout, size, sys);
    for (final btn in [ControlId.a, ControlId.b]) {
      expect((s - _center(layout, size, btn)).distance, greaterThan(1.5 * aDia),
          reason: '$name $sys too close to $btn');
    }
  }

  // Portrait (roomy devices): the shoulders sit just above their cluster
  // (~6-8mm), closer to the thumbs than the top of the control area.
  if (o == Orientation.portrait && shouldersAboveCluster) {
    final lHit = layout.controls[ControlId.l]!.hitRectIn(size, ControlShape.pill);
    final rHit = layout.controls[ControlId.r]!.hitRectIn(size, ControlShape.pill);
    final dpadHit = layout.controls[ControlId.dpad]!.hitRectIn(size, ControlShape.dpad);
    final aTop = a.dy - _roundRadius(layout, size, ControlId.a);
    final gapL = dpadHit.top - lHit.bottom; // L above the D-pad
    final gapR = aTop - rHit.bottom; // R above the A/B cluster
    expect(gapL, inInclusiveRange(5 * _lpPerMm, 9 * _lpPerMm), reason: '$name L gap $gapL');
    expect(gapR, inInclusiveRange(5 * _lpPerMm, 9 * _lpPerMm), reason: '$name R gap $gapR');
  }
}

void main() {
  group('defaultFor portrait', () {
    for (final d in portraitDevices) {
      test('${d.name} satisfies placement + design rules', () {
        final layout =
            GamepadLayout.defaultFor(d.size, d.safe, Orientation.portrait, aspectValue);
        _assertCommonInvariants(layout, d.size, d.safe, 'portrait ${d.name}');
        // Small/near-square control areas use the compact top-corner shoulders.
        final roomy = !d.name.contains('small') && !d.name.contains('foldable');
        _assertDesign(layout, d.size, d.safe, Orientation.portrait, 'portrait ${d.name}',
            shouldersAboveCluster: roomy);

        // The thumb group is anchored to the bottom: Start/Select sit ~6-8mm
        // above the bottom safe edge (not floating high with dead space below).
        final u = _usable(d.size, d.safe);
        for (final id in [ControlId.start, ControlId.select]) {
          final hit = layout.controls[id]!.hitRectIn(d.size, id.shape);
          final bottomGap = u.bottom - hit.bottom;
          expect(bottomGap, inInclusiveRange(6 * _lpPerMm, 8 * _lpPerMm),
              reason: 'portrait ${d.name}: $id bottom gap $bottomGap');
        }
      });
    }
  });

  group('defaultFor landscape', () {
    for (final d in landscapeDevices) {
      test('${d.name} satisfies placement + design rules', () {
        final layout =
            GamepadLayout.defaultFor(d.size, d.safe, Orientation.landscape, aspectValue);
        _assertCommonInvariants(layout, d.size, d.safe, 'landscape ${d.name}');
        _assertDesign(layout, d.size, d.safe, Orientation.landscape, 'landscape ${d.name}');
      });

      test('${d.name} never shrinks the game below 80% of the height', () {
        final game =
            GamepadLayout.gameRect(d.size, d.safe, Orientation.landscape, aspectValue);
        final vMargin = math.max(d.safe.top, d.safe.bottom);
        final vAvail = d.size.height - 2 * vMargin;
        // The floor is 80% of the vertical space, unless the game is already
        // capped by the usable width (can't grow taller without over-wide).
        final floor = math.min(0.8 * vAvail, (d.size.width - d.safe.horizontal) / aspectValue);
        expect(game.height, greaterThanOrEqualTo(floor - 0.6),
            reason: 'landscape ${d.name}: game ${game.height}px below the 80% floor');
      });

      test('${d.name} clears the game by >=3mm, or overlaps only at min size', () {
        final layout =
            GamepadLayout.defaultFor(d.size, d.safe, Orientation.landscape, aspectValue);
        final rects = _rects(layout, d.size);
        final game = GamepadLayout.gameRect(d.size, d.safe, Orientation.landscape, aspectValue);
        const minGap = 3 * _lpPerMm;
        if (rects.values.any((r) => r.overlaps(game))) {
          // Overlap (step 3) is only allowed once the controls reached their
          // minimum (step 2): D-pad ~16mm, A/B ~8mm.
          expect(rects[ControlId.dpad]!.width, closeTo(16 * _lpPerMm, 0.6),
              reason: 'landscape ${d.name}: overlaps but D-pad not at min');
          expect(rects[ControlId.a]!.width, closeTo(8 * _lpPerMm, 0.6),
              reason: 'landscape ${d.name}: overlaps but A not at min');
        } else {
          rects.forEach((id, r) {
            expect(_rectGap(r, game), greaterThanOrEqualTo(minGap - 0.6),
                reason: 'landscape ${d.name}: $id only ${_rectGap(r, game)}px from the game');
          });
        }
      });
    }

    test('typical phone & tablet keep the gap; small phone overlaps at min', () {
      bool overlapsGame(Size s, EdgeInsets i) {
        final game = GamepadLayout.gameRect(s, i, Orientation.landscape, aspectValue);
        final rects = _rects(
            GamepadLayout.defaultFor(s, i, Orientation.landscape, aspectValue), s);
        return rects.values.any((r) => r.overlaps(game));
      }

      // Big enough for full/scaled controls plus a gap:
      expect(overlapsGame(const Size(915, 412),
          const EdgeInsets.only(left: 24, right: 24, bottom: 16)), isFalse,
          reason: 'typical phone should keep the gap');
      expect(overlapsGame(const Size(1280, 800),
          const EdgeInsets.only(left: 24, right: 24, bottom: 16)), isFalse,
          reason: 'tablet should keep the gap (after scaling controls down)');
      // Too small to fit even minimum controls with a gap -> overlap:
      expect(overlapsGame(const Size(640, 360),
          const EdgeInsets.only(left: 16, right: 16, bottom: 16)), isTrue,
          reason: 'small phone must overlap once controls hit their minimum');
    });

    test('game is vertically centred even with a side cutout inset', () {
      // A left/right display cutout can surface as an asymmetric top inset in
      // landscape; the game must stay centred (equal black bands), not shoved
      // down, while still clearing the real insets.
      const size = Size(915, 412);
      const safe = EdgeInsets.only(left: 40, top: 40, right: 24, bottom: 16);
      final game =
          GamepadLayout.gameRect(size, safe, Orientation.landscape, aspectValue);
      final topBand = game.top;
      final bottomBand = size.height - game.bottom;
      expect((topBand - bottomBand).abs(), lessThan(1),
          reason: 'bands not equal: top=$topBand bottom=$bottomBand');
      expect(topBand, greaterThanOrEqualTo(40 - 0.6), reason: 'game under top inset');
      expect(bottomBand, greaterThanOrEqualTo(16 - 0.6), reason: 'game under bottom inset');
    });
  });

  test('sizes grow from phone to tablet but stay under the physical cap', () {
    double dpadW(Size s, EdgeInsets i) => GamepadLayout
        .defaultFor(s, i, Orientation.portrait, aspectValue)
        .controls[ControlId.dpad]!
        .rectIn(s, ControlShape.dpad)
        .width;

    final phone = dpadW(const Size(412, 915), const EdgeInsets.only(bottom: 24));
    final tablet = dpadW(const Size(800, 1280), const EdgeInsets.only(bottom: 24));
    const capPx = 24 * 160 / 25.4; // 24 mm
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
