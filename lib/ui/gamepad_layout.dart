// On-screen gamepad layout: where each control sits and how big it is, per
// orientation, plus global opacity and a haptics toggle. Positions and sizes
// are normalised (0..1) so a layout is resolution-independent. Pure Dart (the
// only Flutter types used are Offset/Rect/Size value types) and unit-tested;
// persisted as JSON via an injectable store.

import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../emulator/gba_core.dart';

enum ControlShape { dpad, round, pill }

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
/// as a fraction of the area's shorter side.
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
    final short = area.shortestSide;
    final base = size * short;
    final center = Offset(cx * area.width, cy * area.height);
    final (w, h) = switch (shape) {
      ControlShape.dpad => (base, base),
      ControlShape.round => (base, base),
      ControlShape.pill => (base, base * 0.42),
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
    // Fill any missing control from defaults (e.g. after adding a new control).
    final defaults = GamepadLayout._defaultFor(_orientationHint);
    for (final id in ControlId.values) {
      controls.putIfAbsent(id, () => defaults.controls[id]!);
    }
    return GamepadLayout(controls);
  }

  // Set transiently by LayoutSettings.fromJson so missing-control backfill uses
  // the right orientation's defaults.
  static bool _orientationHint = false; // false = portrait, true = landscape
  static GamepadLayout _defaultFor(bool landscape) =>
      landscape ? landscapeDefault() : portraitDefault();

  static GamepadLayout portraitDefault() => GamepadLayout({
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

  static GamepadLayout landscapeDefault() => GamepadLayout({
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
}

/// The whole persisted gamepad configuration.
class LayoutSettings {
  LayoutSettings({
    required this.portrait,
    required this.landscape,
    this.opacity = 0.5,
    this.haptics = true,
  });

  GamepadLayout portrait;
  GamepadLayout landscape;
  double opacity;
  bool haptics;

  GamepadLayout forLandscape(bool landscape) => landscape ? this.landscape : portrait;

  factory LayoutSettings.defaults() => LayoutSettings(
        portrait: GamepadLayout.portraitDefault(),
        landscape: GamepadLayout.landscapeDefault(),
      );

  Map<String, dynamic> toJson() => {
        'portrait': portrait.toJson(),
        'landscape': landscape.toJson(),
        'opacity': opacity,
        'haptics': haptics,
      };

  factory LayoutSettings.fromJson(Map<String, dynamic> json) {
    GamepadLayout loadLayout(bool landscape, String key) {
      GamepadLayout._orientationHint = landscape;
      return GamepadLayout.fromJson((json[key] as Map).cast<String, dynamic>());
    }

    return LayoutSettings(
      portrait: loadLayout(false, 'portrait'),
      landscape: loadLayout(true, 'landscape'),
      opacity: (json['opacity'] as num?)?.toDouble() ?? 0.5,
      haptics: json['haptics'] as bool? ?? true,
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
