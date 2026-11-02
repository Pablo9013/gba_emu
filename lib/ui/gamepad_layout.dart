// On-screen gamepad layout.
//
// Positions and sizes are normalised (0..1 of the full screen, size as a
// fraction of the shorter side) so a layout is resolution-independent. The
// default layout is *generated* from the device — available size, safe-area
// insets, orientation and the game's aspect — so controls are a comfortable
// physical size and always fit on screen. A layout the user has never edited is
// "auto" (regenerated on size changes); once edited it is "custom" (kept, but
// clamped into the safe area at runtime).
//
// Everything here is plain value-type logic (no widgets, no platform calls) so
// GamepadLayout.defaultFor and the migration logic are unit-tested directly.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart' show EdgeInsets, Offset, Orientation, Rect, Size;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../emulator/gba_core.dart';
import 'theme.dart';
import 'video.dart';

enum ControlShape { dpad, round, pill }

/// Pill height as a fraction of its width (slim shoulder/system pills).
const double _pillRatio = 0.44;

/// Android minimum touch target (dp). Applies to hit areas, not drawn shapes.
const double _kMinTouch = 48.0;

/// Every placeable control. The D-pad is one control (8-way); the rest are
/// single buttons. Fast-forward and menu are app actions, not GBA buttons.
enum ControlId {
  dpad,
  a,
  b,
  l,
  r,
  start,
  select,
  fastForward,
  menu;

  ControlShape get shape => switch (this) {
        ControlId.dpad => ControlShape.dpad,
        ControlId.a || ControlId.b || ControlId.fastForward || ControlId.menu =>
          ControlShape.round,
        _ => ControlShape.pill,
      };

  String get label => switch (this) {
        ControlId.dpad => '',
        ControlId.a => 'A',
        ControlId.b => 'B',
        ControlId.l => 'L',
        ControlId.r => 'R',
        ControlId.start => 'START',
        ControlId.select => 'SELECT',
        ControlId.fastForward => '»',
        ControlId.menu => '≡',
      };

  /// GBA key bit, or null for app actions (dpad is handled directionally).
  int? get gbaBit => switch (this) {
        ControlId.a => GbaButton.a,
        ControlId.b => GbaButton.b,
        ControlId.l => GbaButton.l,
        ControlId.r => GbaButton.r,
        ControlId.start => GbaButton.start,
        ControlId.select => GbaButton.select,
        _ => null,
      };
}

/// Normalised placement of one control: center (0..1 of the area) and [size]
/// as a fraction of the area's shorter side (the control's primary dimension:
/// diameter for round/dpad, width for pills).
class ControlSpec {
  const ControlSpec(this.cx, this.cy, this.size);
  final double cx;
  final double cy;
  final double size;

  ControlSpec copyWith({double? cx, double? cy, double? size}) =>
      ControlSpec(cx ?? this.cx, cy ?? this.cy, size ?? this.size);

  Map<String, dynamic> toJson() => {'cx': cx, 'cy': cy, 'size': size};

  factory ControlSpec.fromJson(Map<String, dynamic> j) =>
      ControlSpec((j['cx'] as num).toDouble(), (j['cy'] as num).toDouble(),
          (j['size'] as num).toDouble());

  /// The *drawn* rectangle for this control within [area].
  Rect rectIn(Size area, ControlShape shape) {
    final base = size * area.shortestSide;
    final center = Offset(cx * area.width, cy * area.height);
    final (w, h) = switch (shape) {
      ControlShape.dpad => (base, base),
      ControlShape.round => (base, base),
      ControlShape.pill => (base, base * _pillRatio),
    };
    return Rect.fromCenter(center: center, width: w, height: h);
  }

  /// The *touch* rectangle: the drawn rect grown to at least the 48dp minimum
  /// target in each dimension. Hit areas may sit in empty space but the default
  /// layout keeps them from overlapping each other. (For round controls the
  /// real hit shape is the inscribed circle — see [hitContains] — so a tight
  /// diagonal A/B pair whose bounding boxes touch still never both fire.)
  Rect hitRectIn(Size area, ControlShape shape) {
    final r = rectIn(area, shape);
    return Rect.fromCenter(
      center: r.center,
      width: math.max(r.width, _kMinTouch),
      height: math.max(r.height, _kMinTouch),
    );
  }

  /// Whether [point] is inside this control's touch area: a circle for round
  /// controls, the hit rectangle otherwise.
  bool hitContains(Offset point, Size area, ControlShape shape) {
    if (shape == ControlShape.round) {
      final r = rectIn(area, shape);
      final radius = math.max(r.width, _kMinTouch) / 2;
      return (point - r.center).distance <= radius;
    }
    return hitRectIn(area, shape).contains(point);
  }
}

/// One orientation's full set of control placements.
class GamepadLayout {
  GamepadLayout(this.controls);
  final Map<ControlId, ControlSpec> controls;

  GamepadLayout clone() => GamepadLayout({...controls});

  Map<String, dynamic> toJson() =>
      {for (final e in controls.entries) e.key.name: e.value.toJson()};

  factory GamepadLayout.fromJson(Map<String, dynamic> json) {
    final controls = <ControlId, ControlSpec>{};
    final byName = ControlId.values.asNameMap();
    for (final e in json.entries) {
      final id = byName[e.key];
      if (id != null) {
        controls[id] = ControlSpec.fromJson((e.value as Map).cast<String, dynamic>());
      }
    }
    // Backfill any missing control (e.g. a new control added since the layout
    // was saved) at a neutral spot; runtime clamping keeps it on-screen.
    for (final id in ControlId.values) {
      controls.putIfAbsent(id, () => const ControlSpec(0.5, 0.5, 0.12));
    }
    return GamepadLayout(controls);
  }

  // --- geometry & generation ------------------------------------------------

  static const double _lpPerMm = 160.0 / 25.4; // logical px per millimetre
  static const double gbaAspect = GbaCore.screenWidth / GbaCore.screenHeight;

  // (fraction of shortest side, min mm, max mm) for each control's primary dim
  // (diameter for round/dpad, width for pills). These are *drawn* sizes; the
  // 48dp touch floor is applied only to the hit area. Only the D-pad and A/B
  // are large; everything else is deliberately small and secondary.
  static (double, double, double) _sizing(ControlId id) => switch (id) {
        ControlId.dpad => (0.28, 20, 24),
        ControlId.a || ControlId.b => (0.145, 10, 11),
        ControlId.l || ControlId.r => (0.21, 16, 18),
        ControlId.start || ControlId.select => (0.155, 11, 12),
        ControlId.fastForward || ControlId.menu => (0.10, 7, 8),
      };

  static double _edge(double short) => 4.0 * _lpPerMm; // ~4mm edge margin
  static double _gap(double short) => 2.5 * _lpPerMm; // ~2.5mm A/B & pair gap

  /// How far controls may shrink below their comfortable size when the side
  /// columns are tight (landscape). 0.8 of the min takes the D-pad from 20->16mm
  /// and A/B from 10->8mm; hit areas stay >=48dp via [_hit].
  static const double _minScaleOfMin = 0.8;

  /// Drawn primary dimension (logical px) at [scale] (1.0 = comfortable size):
  /// scales with the screen, clamped to a physical range, then shrunk by
  /// [scale] but never below [_minScaleOfMin] of the control's minimum.
  static double _primaryPx(ControlId id, double short, [double scale = 1.0]) {
    final (frac, minMm, maxMm) = _sizing(id);
    final full = (frac * short).clamp(minMm * _lpPerMm, maxMm * _lpPerMm);
    final floor = _minScaleOfMin * minMm * _lpPerMm;
    return math.max(floor, full * scale);
  }

  /// Drawn (width, height) in logical px at [scale].
  static (double, double) _drawn(ControlId id, double short, [double scale = 1.0]) {
    final px = _primaryPx(id, short, scale);
    return id.shape == ControlShape.pill ? (px, px * _pillRatio) : (px, px);
  }

  /// Hit (width, height): drawn grown to at least the 48dp target.
  static (double, double) _hit(ControlId id, double short, [double scale = 1.0]) {
    final (w, h) = _drawn(id, short, scale);
    return (math.max(w, _kMinTouch), math.max(h, _kMinTouch));
  }

  static Rect _usable(Size available, EdgeInsets safe) => Rect.fromLTRB(
      safe.left, safe.top, available.width - safe.right, available.height - safe.bottom);

  // Half the width/height the A/B cluster occupies (using hit sizes), so it can
  // be mirrored against the D-pad and kept inside the safe area.
  static double _clusterExtent(double short, [double scale = 1.0]) {
    final aH = _hit(ControlId.a, short, scale).$1;
    final bH = _hit(ControlId.b, short, scale).$1;
    final dist = aH / 2 + bH / 2 + _gap(short);
    final off = dist / 2 / math.sqrt2; // 45-degree diagonal half-offset
    return off + math.max(aH, bH) / 2;
  }

  // The two button centres of the A/B cluster around [cc]: B lower-left of A.
  static (Offset, Offset) _cluster(Offset cc, double short, [double scale = 1.0]) {
    final aH = _hit(ControlId.a, short, scale).$1;
    final bH = _hit(ControlId.b, short, scale).$1;
    final dist = aH / 2 + bH / 2 + _gap(short);
    final off = dist / 2 / math.sqrt2;
    return (cc + Offset(off, -off), cc + Offset(-off, off));
  }

  /// Width a side column needs for the main control at [scale] (landscape),
  /// including the ~4mm edge margin on each side (so the game-side gap holds).
  static double _columnNeed(double short, [double scale = 1.0]) {
    final main =
        math.max(_hit(ControlId.dpad, short, scale).$1, _clusterExtent(short, scale) * 2);
    return _edge(short) * 2 + main;
  }

  /// Largest control [scale] in 0..1 whose columns fit within [availCol]. Scale
  /// 0 means fully floored (the smallest controls); if even that overflows the
  /// column, the caller lets the controls overlap the game. Monotonic in scale,
  /// so a short binary search suffices.
  static double _fitScale(double short, double availCol) {
    if (_columnNeed(short, 0.0) > availCol) return 0.0; // overlap: nothing fits
    if (_columnNeed(short, 1.0) <= availCol) return 1.0; // full size fits
    var lo = 0.0, hi = 1.0;
    for (var i = 0; i < 24; i++) {
      final m = (lo + hi) / 2;
      if (_columnNeed(short, m) <= availCol) {
        lo = m;
      } else {
        hi = m;
      }
    }
    return lo;
  }

  /// Landscape game rect + the control [scale] it implies, computed together so
  /// the screen and the layout agree. Order when the columns are tight: (1)
  /// shrink the game to a floor of 80% of the available height, (2) scale the
  /// controls down toward their minimum, (3) only then let controls overlap.
  static (Rect, double) _landscapeFit(
      Size available, EdgeInsets safe, double aspect) {
    final u = _usable(available, safe);
    final short = available.shortestSide;
    // The cutout sits on a side, not the top, so centre vertically in the full
    // height clearing whichever vertical inset is larger (equal black bands).
    final vMargin = math.max(safe.top, safe.bottom);
    final vAvail = available.height - 2 * vMargin;
    final ghMax = math.min(vAvail, u.width / aspect);
    final floorGh = 0.8 * vAvail;

    // Largest game that still leaves full-size columns with the gap.
    final needFull = _columnNeed(short, 1.0);
    final ghGapFull = math.min(ghMax, (u.width - 2 * needFull) / aspect);

    double gh, scale;
    if (ghGapFull >= floorGh) {
      gh = ghGapFull; // game kept as large as possible; full controls + gap
      scale = 1.0;
    } else {
      gh = math.min(floorGh, ghMax); // step 1: 80% floor
      final availCol = (u.width - gh * aspect) / 2;
      scale = _fitScale(short, availCol); // step 2 (and step 3 via scale 0)
    }
    final gw = gh * aspect;
    final game = Rect.fromLTWH(
        u.left + (u.width - gw) / 2, (available.height - gh) / 2, gw, gh);
    return (game, scale);
  }

  /// Where the game image goes: top full-width in portrait; centred in
  /// landscape, shrunk (to a floor) so the side columns can hold the controls.
  /// Shared by the layout and the screen so they stay aligned.
  static Rect gameRect(Size available, EdgeInsets safe, Orientation o, double aspect) {
    final u = _usable(available, safe);
    if (o == Orientation.portrait) {
      final gw = u.width;
      final gh = math.min(gw / aspect, u.height);
      return Rect.fromLTWH(u.left, u.top, gh * aspect, gh);
    }
    return _landscapeFit(available, safe, aspect).$1;
  }

  /// Generates a default layout adapted to the device, grouped to look designed:
  /// a large D-pad and a tight A/B cluster mirrored across the screen on one
  /// line, slim shoulders in the top corners, small Start/Select below centre,
  /// and tiny fast-forward/menu out of the thumbs' way.
  static GamepadLayout defaultFor(
      Size available, EdgeInsets safe, Orientation o, double aspect) {
    final short = available.shortestSide;
    final u = _usable(available, safe);
    // Landscape may shrink controls to fit the side columns; portrait never does.
    final (game, scale) = o == Orientation.landscape
        ? _landscapeFit(available, safe, aspect)
        : (gameRect(available, safe, o, aspect), 1.0);
    final em = _edge(short);
    final gap = _gap(short);
    final controls = <ControlId, ControlSpec>{};

    void place(ControlId id, Offset c, [double s = 1.0]) => controls[id] = ControlSpec(
        c.dx / available.width, c.dy / available.height, _drawn(id, short, s).$1 / short);

    // Mirror distance from each screen edge for the main controls.
    final edgeDist =
        em + math.max(_hit(ControlId.dpad, short, scale).$1 / 2, _clusterExtent(short, scale));

    if (o == Orientation.portrait) {
      final ca = Rect.fromLTRB(u.left, game.bottom, u.right, u.bottom);
      final mainHalf = math.max(_hit(ControlId.dpad, short).$2 / 2, _clusterExtent(short));
      final ssHalfH = _hit(ControlId.start, short).$2 / 2;
      final dpadHalf = _hit(ControlId.dpad, short).$2 / 2;
      final clusterHalf = _clusterExtent(short);
      final lHalf = _hit(ControlId.l, short).$2 / 2;
      final ffHalf = _hit(ControlId.fastForward, short).$2 / 2;
      final ffW = _hit(ControlId.fastForward, short).$1;
      const above = 7.0 * _lpPerMm; // L/R sit ~7mm above their cluster

      // Fast-forward / menu stay in the top row, just under the game.
      final sysY = ca.top + em + ffHalf;
      // Anchor the thumb controls to the bottom: Start/Select ~7mm above the
      // bottom safe edge, with the main line (D-pad / A-B) and the shoulders
      // stacked upward from there using the usual spacing. This keeps the group
      // in reach instead of floating high with dead space underneath.
      const ssAbove = 7.0 * _lpPerMm; // Start/Select ~7mm above the bottom edge
      final ssY = ca.bottom - ssAbove - ssHalfH;
      final maxMainY = ssY - ssHalfH - em - mainHalf;
      // Room to drop the shoulders to just above their cluster?
      final minMainY = sysY + ffHalf + gap + 2 * lHalf + above + dpadHalf;
      final roomy = minMainY <= maxMainY;

      final mainY = roomy
          ? maxMainY
          : math.min(ca.top + ca.height * 0.58, maxMainY);

      place(ControlId.dpad, Offset(u.left + edgeDist, mainY));
      final (aC, bC) = _cluster(Offset(u.right - edgeDist, mainY), short);
      place(ControlId.a, aC);
      place(ControlId.b, bC);

      if (roomy) {
        // Slim shoulders just above their cluster, aligned to the edge margin.
        place(ControlId.l,
            Offset(u.left + em + _drawn(ControlId.l, short).$1 / 2, mainY - dpadHalf - above - lHalf));
        place(ControlId.r,
            Offset(u.right - em - _drawn(ControlId.r, short).$1 / 2, mainY - clusterHalf - above - lHalf));
        // Fast-forward / menu: a small pair centred in the top row.
        place(ControlId.fastForward, Offset(u.center.dx - ffW / 2 - gap / 2, sysY));
        place(ControlId.menu, Offset(u.center.dx + ffW / 2 + gap / 2, sysY));
      } else {
        // Compact (short control areas): shoulders in the top corners, with
        // fast-forward/menu between them (stacked if the gap is tight).
        final topY = ca.top + em + lHalf;
        place(ControlId.l, Offset(u.left + em + _drawn(ControlId.l, short).$1 / 2, topY));
        place(ControlId.r, Offset(u.right - em - _drawn(ControlId.r, short).$1 / 2, topY));
        final lHitRight = u.left + em + _drawn(ControlId.l, short).$1 / 2 + _hit(ControlId.l, short).$1 / 2;
        final rHitLeft = u.right - em - _drawn(ControlId.r, short).$1 / 2 - _hit(ControlId.r, short).$1 / 2;
        if (rHitLeft - lHitRight >= 2 * ffW + 3 * gap) {
          place(ControlId.fastForward, Offset(u.center.dx - ffW / 2 - gap / 2, topY));
          place(ControlId.menu, Offset(u.center.dx + ffW / 2 + gap / 2, topY));
        } else {
          place(ControlId.fastForward, Offset(u.center.dx, topY));
          place(ControlId.menu, Offset(u.center.dx, topY + ffHalf + gap + ffHalf));
        }
      }

      // Start/Select small pair, centred below the main line (ssY anchored to
      // the bottom edge above).
      final selHalf = _hit(ControlId.select, short).$1 / 2;
      final stHalf = _hit(ControlId.start, short).$1 / 2;
      place(ControlId.select, Offset(u.center.dx - selHalf - gap / 2, ssY));
      place(ControlId.start, Offset(u.center.dx + stHalf + gap / 2, ssY));
    } else {
      // Mirrored rows down each side column: shoulder, main (D-pad / A-B),
      // Start/Select, then fast-forward/menu. Both columns use identical row
      // heights so the D-pad and the A/B cluster land on the same line.
      final lx = u.left + edgeDist;
      final rx = u.right - edgeDist;
      final rowGap = gap;
      final shoulderH = _hit(ControlId.l, short, scale).$2;
      final mainH = math.max(_hit(ControlId.dpad, short, scale).$2, _clusterExtent(short, scale) * 2);
      final secH = _hit(ControlId.start, short, scale).$2;
      final sysH = _hit(ControlId.fastForward, short, scale).$2;
      final total = shoulderH + mainH + secH + sysH + rowGap * 3;
      var y = u.top + math.max(em, (u.height - total) / 2);
      double rowCenter(double h) {
        final c = y + h / 2;
        y += h + rowGap;
        return c;
      }

      final shoulderY = rowCenter(shoulderH);
      place(ControlId.l, Offset(lx, shoulderY), scale);
      place(ControlId.r, Offset(rx, shoulderY), scale);
      final mainY = rowCenter(mainH);
      place(ControlId.dpad, Offset(lx, mainY), scale);
      final (aC, bC) = _cluster(Offset(rx, mainY), short, scale);
      place(ControlId.a, aC, scale);
      place(ControlId.b, bC, scale);
      final secY = rowCenter(secH);
      place(ControlId.select, Offset(lx, secY), scale);
      place(ControlId.start, Offset(rx, secY), scale);
      final sysY = rowCenter(sysH);
      place(ControlId.fastForward, Offset(lx, sysY), scale);
      place(ControlId.menu, Offset(rx, sysY), scale);
    }
    return GamepadLayout(controls);
  }

  /// Nudges every control fully inside the current safe area (used for custom
  /// layouts when the screen is smaller than when they were made).
  static GamepadLayout clampToSafe(GamepadLayout layout, Size available, EdgeInsets safe) {
    final u = _usable(available, safe);
    final out = <ControlId, ControlSpec>{};
    for (final e in layout.controls.entries) {
      final id = e.key;
      final s = e.value;
      final rect = s.rectIn(available, id.shape);
      final w = rect.width, h = rect.height;
      final cx = w >= u.width
          ? u.center.dx
          : (s.cx * available.width).clamp(u.left + w / 2, u.right - w / 2);
      final cy = h >= u.height
          ? u.center.dy
          : (s.cy * available.height).clamp(u.top + h / 2, u.bottom - h / 2);
      out[id] = ControlSpec(cx / available.width, cy / available.height, s.size);
    }
    return GamepadLayout(out);
  }

  // --- legacy (v1) fixed defaults, kept only for migration ------------------

  static GamepadLayout legacyPortraitDefault() => GamepadLayout({
        ControlId.dpad: const ControlSpec(0.23, 0.52, 0.52),
        ControlId.a: const ControlSpec(0.86, 0.46, 0.22),
        ControlId.b: const ControlSpec(0.73, 0.60, 0.22),
        ControlId.l: const ControlSpec(0.15, 0.10, 0.22),
        ControlId.r: const ControlSpec(0.85, 0.10, 0.22),
        ControlId.select: const ControlSpec(0.40, 0.90, 0.20),
        ControlId.start: const ControlSpec(0.60, 0.90, 0.20),
        ControlId.fastForward: const ControlSpec(0.50, 0.14, 0.15),
        ControlId.menu: const ControlSpec(0.50, 0.42, 0.14),
      });

  static GamepadLayout legacyLandscapeDefault() => GamepadLayout({
        ControlId.dpad: const ControlSpec(0.11, 0.58, 0.30),
        ControlId.a: const ControlSpec(0.94, 0.52, 0.12),
        ControlId.b: const ControlSpec(0.87, 0.66, 0.12),
        ControlId.l: const ControlSpec(0.10, 0.12, 0.12),
        ControlId.r: const ControlSpec(0.90, 0.12, 0.12),
        ControlId.select: const ControlSpec(0.43, 0.92, 0.11),
        ControlId.start: const ControlSpec(0.57, 0.92, 0.11),
        ControlId.fastForward: const ControlSpec(0.08, 0.92, 0.09),
        ControlId.menu: const ControlSpec(0.92, 0.92, 0.09),
      });

  /// True if two layouts match within a small tolerance (used to decide whether
  /// a stored v1 layout was the untouched default, i.e. still "auto").
  static bool approxEqual(GamepadLayout a, GamepadLayout b) {
    for (final id in ControlId.values) {
      final x = a.controls[id], y = b.controls[id];
      if (x == null || y == null) return false;
      if ((x.cx - y.cx).abs() > 1e-6 ||
          (x.cy - y.cy).abs() > 1e-6 ||
          (x.size - y.size).abs() > 1e-6) {
        return false;
      }
    }
    return true;
  }
}

/// The whole persisted gamepad configuration. A null [portraitCustom] /
/// [landscapeCustom] means "auto" — regenerated from the device each time.
class LayoutSettings {
  LayoutSettings({
    this.portraitCustom,
    this.landscapeCustom,
    this.opacity = 1.0,
    this.haptics = true,
    this.hideSystemBars = true,
    this.themeMode = AppThemeMode.dark,
    this.accent = Accent.orange,
    this.ffSpeedIndex = 1,
    this.showSpeed = false,
    this.rumble = true,
    this.tiltSensitivity = 1.0,
    this.gyroSensitivity = 1.0,
    this.videoScaling = VideoScaling.fit,
    this.videoFilter = VideoFilter.sharp,
    this.filterIntensity = 0.5,
    this.colorCorrection = false,
  });

  GamepadLayout? portraitCustom;
  GamepadLayout? landscapeCustom;
  double opacity;
  bool haptics;
  bool hideSystemBars;
  AppThemeMode themeMode;
  Accent accent;

  /// Index into the fast-forward speed options (2x/3x/4x/max); the default is 3x.
  int ffSpeedIndex;

  /// Show the on-screen emulation performance overlay (FPS / speed / audio).
  bool showSpeed;

  /// Drive the phone's vibration motor from cartridge rumble (M3). On by default.
  bool rumble;

  /// Motion-control sensitivity multipliers (1.0 = mGBA's base scaling), tuned
  /// per-game in the in-game menu for tilt and gyro cartridges.
  double tiltSensitivity;
  double gyroSensitivity;

  /// Video options (M4): how the frame scales, the pixel filter, that filter's
  /// strength, and GBA colour correction.
  VideoScaling videoScaling;
  VideoFilter videoFilter;
  double filterIntensity;
  bool colorCorrection;

  static const int schemaVersion = 4;

  factory LayoutSettings.defaults() => LayoutSettings();

  bool isCustom(Orientation o) =>
      (o == Orientation.portrait ? portraitCustom : landscapeCustom) != null;

  /// The layout to render now: a clamped custom layout, or a freshly generated
  /// default that fits the current screen.
  GamepadLayout resolve(Orientation o, Size available, EdgeInsets safe, double aspect) {
    final custom = o == Orientation.portrait ? portraitCustom : landscapeCustom;
    return custom != null
        ? GamepadLayout.clampToSafe(custom, available, safe)
        : GamepadLayout.defaultFor(available, safe, o, aspect);
  }

  void setCustom(Orientation o, GamepadLayout layout) {
    if (o == Orientation.portrait) {
      portraitCustom = layout;
    } else {
      landscapeCustom = layout;
    }
  }

  void resetToAuto(Orientation o) {
    if (o == Orientation.portrait) {
      portraitCustom = null;
    } else {
      landscapeCustom = null;
    }
  }

  Map<String, dynamic> toJson() => {
        'version': schemaVersion,
        'opacity': opacity,
        'haptics': haptics,
        'hideSystemBars': hideSystemBars,
        'themeMode': themeMode.name,
        'accent': accent.name,
        'ffSpeedIndex': ffSpeedIndex,
        'showSpeed': showSpeed,
        'rumble': rumble,
        'tiltSensitivity': tiltSensitivity,
        'gyroSensitivity': gyroSensitivity,
        'videoScaling': videoScaling.name,
        'videoFilter': videoFilter.name,
        'filterIntensity': filterIntensity,
        'colorCorrection': colorCorrection,
        'portrait': portraitCustom?.toJson(),
        'landscape': landscapeCustom?.toJson(),
      };

  factory LayoutSettings.fromJson(Map<String, dynamic> json) {
    final version = (json['version'] as num?)?.toInt() ?? 1;
    // v4 brightened the default control opacity to fully opaque; reset older
    // files (the whole control look changed in the v0.6 redesign).
    final opacity =
        version < 4 ? 1.0 : ((json['opacity'] as num?)?.toDouble() ?? 1.0);
    final haptics = json['haptics'] as bool? ?? true;
    final hideBars = json['hideSystemBars'] as bool? ?? true;
    // Theme settings arrived in v3; older files default to dark / orange.
    final themeMode = AppThemeMode.byName(json['themeMode'] as String?);
    final accent = Accent.byName(json['accent'] as String?);
    final ffSpeedIndex = ((json['ffSpeedIndex'] as num?)?.toInt() ?? 1).clamp(0, 3);
    final showSpeed = json['showSpeed'] as bool? ?? false;
    final rumble = json['rumble'] as bool? ?? true;
    final tiltSensitivity = (json['tiltSensitivity'] as num?)?.toDouble() ?? 1.0;
    final gyroSensitivity = (json['gyroSensitivity'] as num?)?.toDouble() ?? 1.0;
    final videoScaling = VideoScaling.byName(json['videoScaling'] as String?);
    final videoFilter = VideoFilter.byName(json['videoFilter'] as String?);
    final filterIntensity = (json['filterIntensity'] as num?)?.toDouble() ?? 0.5;
    final colorCorrection = json['colorCorrection'] as bool? ?? false;

    GamepadLayout? layoutAt(String key) {
      final v = json[key];
      return v == null ? null : GamepadLayout.fromJson((v as Map).cast<String, dynamic>());
    }

    if (version >= 2) {
      return LayoutSettings(
        portraitCustom: layoutAt('portrait'),
        landscapeCustom: layoutAt('landscape'),
        opacity: opacity,
        haptics: haptics,
        hideSystemBars: hideBars,
        themeMode: themeMode,
        accent: accent,
        ffSpeedIndex: ffSpeedIndex,
        showSpeed: showSpeed,
        rumble: rumble,
        tiltSensitivity: tiltSensitivity,
        gyroSensitivity: gyroSensitivity,
        videoScaling: videoScaling,
        videoFilter: videoFilter,
        filterIntensity: filterIntensity,
        colorCorrection: colorCorrection,
      );
    }

    // v1 migration: layouts were always stored. A stored layout equal to the
    // old fixed default was never edited -> treat as auto (null); otherwise it
    // was customised -> keep it.
    final p = layoutAt('portrait');
    final l = layoutAt('landscape');
    return LayoutSettings(
      portraitCustom:
          (p != null && !GamepadLayout.approxEqual(p, GamepadLayout.legacyPortraitDefault()))
              ? p
              : null,
      landscapeCustom:
          (l != null && !GamepadLayout.approxEqual(l, GamepadLayout.legacyLandscapeDefault()))
              ? l
              : null,
      opacity: opacity,
      haptics: haptics,
      hideSystemBars: hideBars,
      themeMode: themeMode,
      accent: accent,
      ffSpeedIndex: ffSpeedIndex,
      showSpeed: showSpeed,
      rumble: rumble,
      tiltSensitivity: tiltSensitivity,
      gyroSensitivity: gyroSensitivity,
      videoScaling: videoScaling,
      videoFilter: videoFilter,
      filterIntensity: filterIntensity,
      colorCorrection: colorCorrection,
    );
  }
}

/// Where the layout is persisted. Injectable for tests.
abstract class LayoutStore {
  Future<String?> read();
  Future<void> write(String data);
}

class FileLayoutStore implements LayoutStore {
  Future<File> _file() async {
    final docs = await getApplicationDocumentsDirectory();
    return File(p.join(docs.path, 'gba', 'layout.json'));
  }

  @override
  Future<String?> read() async {
    final f = await _file();
    return await f.exists() ? f.readAsString() : null;
  }

  @override
  Future<void> write(String data) async {
    final f = await _file();
    await f.parent.create(recursive: true);
    await f.writeAsString(data);
  }
}

/// Loads [LayoutSettings] (defaults if absent/corrupt) and saves them.
class LayoutRepository {
  LayoutRepository(this._store);
  final LayoutStore _store;

  Future<LayoutSettings> load() async {
    final raw = await _store.read();
    if (raw == null) return LayoutSettings.defaults();
    try {
      return LayoutSettings.fromJson((jsonDecode(raw) as Map).cast<String, dynamic>());
    } catch (_) {
      return LayoutSettings.defaults();
    }
  }

  Future<void> save(LayoutSettings settings) =>
      _store.write(jsonEncode(settings.toJson()));
}
