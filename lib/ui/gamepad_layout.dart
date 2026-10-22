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

enum ControlShape { dpad, round, pill }

/// Pill height as a fraction of its width.
const double _pillRatio = 0.5;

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

  /// The on-screen rectangle for this control within [area].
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
  static const double _minTouch = 48.0; // Android minimum touch target (dp)
  static const double gbaAspect = GbaCore.screenWidth / GbaCore.screenHeight;

  // (fraction of shortest side, min mm, max mm) for each control's primary dim.
  static (double, double, double) _sizing(ControlId id) => switch (id) {
        ControlId.dpad => (0.34, 19, 28),
        ControlId.a || ControlId.b => (0.17, 10, 14),
        ControlId.l || ControlId.r => (0.30, 16, 24),
        ControlId.start || ControlId.select => (0.20, 15, 20),
        ControlId.fastForward || ControlId.menu => (0.13, 9, 12),
      };

  /// Primary dimension (logical px) of a control on a screen whose shorter side
  /// is [short]: scales with the screen but is clamped to a comfortable
  /// physical range, and never smaller than the 48dp touch target.
  static double _primaryPx(ControlId id, double short) {
    final (frac, minMm, maxMm) = _sizing(id);
    var px = (frac * short).clamp(minMm * _lpPerMm, maxMm * _lpPerMm);
    if (id.shape == ControlShape.pill) {
      if (px * _pillRatio < _minTouch) px = _minTouch / _pillRatio;
    } else if (px < _minTouch) {
      px = _minTouch;
    }
    return px;
  }

  /// (width, height) in logical px.
  static (double, double) _wh(ControlId id, double short) {
    final px = _primaryPx(id, short);
    return id.shape == ControlShape.pill ? (px, px * _pillRatio) : (px, px);
  }

  static Rect _usable(Size available, EdgeInsets safe) => Rect.fromLTRB(
      safe.left, safe.top, available.width - safe.right, available.height - safe.bottom);

  /// Where the game image goes: top full-width in portrait, centred and
  /// height-filling in landscape. Shared by the layout and the screen so they
  /// stay aligned.
  static Rect gameRect(Size available, EdgeInsets safe, Orientation o, double aspect) {
    final u = _usable(available, safe);
    if (o == Orientation.portrait) {
      final gw = u.width;
      final gh = math.min(gw / aspect, u.height);
      return Rect.fromLTWH(u.left, u.top, gh * aspect == gw ? gw : gh * aspect, gh);
    }
    var gh = u.height;
    var gw = gh * aspect;
    if (gw > u.width) {
      gw = u.width;
      gh = gw / aspect;
    }
    return Rect.fromLTWH(u.left + (u.width - gw) / 2, u.top + (u.height - gh) / 2, gw, gh);
  }

  /// Generates a default layout adapted to the device. Guarantees (checked by
  /// tests): every control is inside the safe area, no two overlap, every
  /// control is >= 48dp, and in landscape nothing overlaps the game when the
  /// side columns are wide enough.
  static GamepadLayout defaultFor(
      Size available, EdgeInsets safe, Orientation o, double aspect) {
    final short = available.shortestSide;
    final u = _usable(available, safe);
    final game = gameRect(available, safe, o, aspect);
    final controls = <ControlId, ControlSpec>{};
    const m = 8.0;

    Offset clampCenter(Offset c, double w, double h, Rect b) => Offset(
          w >= b.width ? b.center.dx : c.dx.clamp(b.left + w / 2, b.right - w / 2),
          h >= b.height ? b.center.dy : c.dy.clamp(b.top + h / 2, b.bottom - h / 2),
        );

    void placeSized(ControlId id, Offset center, Rect bounds, double primary) {
      final w = primary;
      final h = id.shape == ControlShape.pill ? primary * _pillRatio : primary;
      final c = clampCenter(center, w, h, bounds);
      controls[id] =
          ControlSpec(c.dx / available.width, c.dy / available.height, primary / short);
    }

    void put(ControlId id, Offset center, Rect bounds) =>
        placeSized(id, center, bounds, _primaryPx(id, short));

    if (o == Orientation.portrait) {
      final ca = Rect.fromLTRB(u.left + m, game.bottom + m, u.right - m, u.bottom - m);
      final topH = math.max(_wh(ControlId.l, short).$2, _wh(ControlId.r, short).$2);
      final ssH = math.max(_wh(ControlId.start, short).$2, _wh(ControlId.select, short).$2);
      final topBand = Rect.fromLTRB(ca.left, ca.top, ca.right, ca.top + topH);
      final botBand = Rect.fromLTRB(ca.left, ca.bottom - ssH, ca.right, ca.bottom);
      final mid = Rect.fromLTRB(ca.left, topBand.bottom + m, ca.right, botBand.top - m);

      // Shoulders in the top corners.
      final lHalf = Rect.fromLTRB(topBand.left, topBand.top, topBand.center.dx, topBand.bottom);
      final rHalf = Rect.fromLTRB(topBand.center.dx, topBand.top, topBand.right, topBand.bottom);
      put(ControlId.l, Offset(lHalf.left + _wh(ControlId.l, short).$1 / 2, lHalf.center.dy), lHalf);
      put(ControlId.r, Offset(rHalf.right - _wh(ControlId.r, short).$1 / 2, rHalf.center.dy), rHalf);

      // Middle: D-pad | fast-forward/menu | A/B, in disjoint columns.
      final colL = Rect.fromLTRB(mid.left, mid.top, mid.left + mid.width * 0.40, mid.bottom);
      final colC = Rect.fromLTRB(colL.right, mid.top, colL.right + mid.width * 0.20, mid.bottom);
      final colR = Rect.fromLTRB(colC.right, mid.top, mid.right, mid.bottom);
      put(ControlId.dpad, colL.center, colL);
      final cTop = Rect.fromLTRB(colC.left, colC.top, colC.right, colC.center.dy);
      final cBot = Rect.fromLTRB(colC.left, colC.center.dy, colC.right, colC.bottom);
      put(ControlId.fastForward, cTop.center, cTop);
      put(ControlId.menu, cBot.center, cBot);
      final rTop = Rect.fromLTRB(colR.left, colR.top, colR.right, colR.center.dy);
      final rBot = Rect.fromLTRB(colR.left, colR.center.dy, colR.right, colR.bottom);
      put(ControlId.a, Offset(rTop.right, rTop.center.dy), rTop); // upper-right
      put(ControlId.b, Offset(rBot.left, rBot.center.dy), rBot); // lower-left, gap below A

      // Start/Select centred at the bottom.
      final sw = _wh(ControlId.select, short).$1;
      final stw = _wh(ControlId.start, short).$1;
      put(ControlId.select, Offset(botBand.center.dx - sw / 2 - m, botBand.center.dy),
          Rect.fromLTRB(botBand.left, botBand.top, botBand.center.dx, botBand.bottom));
      put(ControlId.start, Offset(botBand.center.dx + stw / 2 + m, botBand.center.dy),
          Rect.fromLTRB(botBand.center.dx, botBand.top, botBand.right, botBand.bottom));
    } else {
      // Side columns beside the centred game.
      final leftCol = Rect.fromLTRB(u.left, u.top, game.left, u.bottom);
      final rightCol = Rect.fromLTRB(game.right, u.top, u.right, u.bottom);
      _stackColumn(leftCol, u, short, m,
          [ControlId.l, ControlId.dpad, ControlId.select, ControlId.fastForward], placeSized);
      _stackColumn(rightCol, u, short, m,
          [ControlId.r, ControlId.a, ControlId.b, ControlId.start, ControlId.menu], placeSized);
    }
    return GamepadLayout(controls);
  }

  // Stacks controls vertically, centred, within a column. Each control owns a
  // disjoint vertical cell so stacking never overlaps; if the natural stack is
  // taller than the column it is scaled down (never below the 48dp target).
  static void _stackColumn(Rect col, Rect usable, double short, double m,
      List<ControlId> ids, void Function(ControlId, Offset, Rect, double) place) {
    var natural = 0.0;
    for (final id in ids) {
      natural += _wh(id, short).$2;
    }
    final content = natural + m * (ids.length - 1);
    final avail = col.height - 2 * m;
    final scale = (content > avail && avail > 0) ? avail / content : 1.0;

    double scaledPrimary(ControlId id) {
      var primary = _primaryPx(id, short) * scale;
      if (id.shape == ControlShape.pill) {
        if (primary * _pillRatio < _minTouch) primary = _minTouch / _pillRatio;
      } else if (primary < _minTouch) {
        primary = _minTouch;
      }
      return primary;
    }

    var total = 0.0;
    for (final id in ids) {
      final p = scaledPrimary(id);
      total += (id.shape == ControlShape.pill ? p * _pillRatio : p);
    }
    total += m * (ids.length - 1);

    var y = col.top + math.max(m, (col.height - total) / 2);
    for (final id in ids) {
      final primary = scaledPrimary(id);
      final h = id.shape == ControlShape.pill ? primary * _pillRatio : primary;
      final cell = Rect.fromLTRB(usable.left, y, usable.right, y + h);
      place(id, Offset(col.center.dx, y + h / 2), cell, primary);
      y += h + m;
    }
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
    this.opacity = 0.5,
    this.haptics = true,
    this.hideSystemBars = true,
  });

  GamepadLayout? portraitCustom;
  GamepadLayout? landscapeCustom;
  double opacity;
  bool haptics;
  bool hideSystemBars;

  static const int schemaVersion = 2;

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
        'portrait': portraitCustom?.toJson(),
        'landscape': landscapeCustom?.toJson(),
      };

  factory LayoutSettings.fromJson(Map<String, dynamic> json) {
    final version = (json['version'] as num?)?.toInt() ?? 1;
    final opacity = (json['opacity'] as num?)?.toDouble() ?? 0.5;
    final haptics = json['haptics'] as bool? ?? true;
    final hideBars = json['hideSystemBars'] as bool? ?? true;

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
