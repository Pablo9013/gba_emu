import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/ui/gamepad_layout.dart';

class _MemStore implements LayoutStore {
  String? data;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> write(String d) async => data = d;
}

void main() {
  test('ControlSpec JSON round-trips', () {
    const s = ControlSpec(0.25, 0.5, 0.3);
    final back = ControlSpec.fromJson(s.toJson());
    expect(back.cx, 0.25);
    expect(back.cy, 0.5);
    expect(back.size, 0.3);
  });

  test('defaults define every control in both orientations', () {
    for (final layout in [
      GamepadLayout.portraitDefault(),
      GamepadLayout.landscapeDefault(),
    ]) {
      for (final id in ControlId.values) {
        expect(layout.controls[id], isNotNull, reason: 'missing $id');
      }
    }
  });

  test('LayoutSettings JSON round-trips opacity, haptics and layouts', () {
    final s = LayoutSettings.defaults()
      ..opacity = 0.33
      ..haptics = false;
    s.portrait.controls[ControlId.a] = const ControlSpec(0.1, 0.2, 0.3);

    final back = LayoutSettings.fromJson(s.toJson());
    expect(back.opacity, 0.33);
    expect(back.haptics, false);
    expect(back.portrait.controls[ControlId.a]!.cx, 0.1);
    expect(back.landscape.controls[ControlId.dpad], isNotNull);
  });

  test('fromJson backfills a control missing from stored JSON', () {
    final json = GamepadLayout.portraitDefault().toJson()..remove('menu');
    final layout = GamepadLayout.fromJson(json);
    expect(layout.controls[ControlId.menu], isNotNull); // filled from defaults
  });

  group('LayoutRepository', () {
    test('load returns defaults when nothing is stored', () async {
      final repo = LayoutRepository(_MemStore());
      final s = await repo.load();
      expect(s.opacity, 0.5);
      expect(s.haptics, true);
      expect(s.portrait.controls.length, ControlId.values.length);
    });

    test('save then load round-trips', () async {
      final store = _MemStore();
      final repo = LayoutRepository(store);
      final s = LayoutSettings.defaults()..opacity = 0.9;
      s.landscape.controls[ControlId.b] = const ControlSpec(0.7, 0.7, 0.2);
      await repo.save(s);

      final loaded = await LayoutRepository(store).load();
      expect(loaded.opacity, 0.9);
      expect(loaded.landscape.controls[ControlId.b]!.cx, 0.7);
    });

    test('corrupt JSON falls back to defaults', () async {
      final store = _MemStore()..data = 'not json {';
      final s = await LayoutRepository(store).load();
      expect(s.opacity, 0.5);
    });
  });

  test('rectIn centers the control and respects shape', () {
    const area = Size(200, 100); // shortestSide = 100
    const spec = ControlSpec(0.5, 0.5, 0.5); // base = 50
    final dpad = spec.rectIn(area, ControlShape.dpad);
    expect(dpad.center, const Offset(100, 50));
    expect(dpad.width, 50);
    expect(dpad.height, 50);

    final pill = spec.rectIn(area, ControlShape.pill);
    expect(pill.width, 50);
    expect(pill.height, closeTo(21, 0.001)); // base * 0.42
  });
}
