import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/gba_core.dart';
import 'package:gba_emu/input/controller_mappings.dart';
import 'package:gba_emu/input/controller_profile.dart';
import 'package:gba_emu/input/input_router.dart';

class _MemStore implements MappingStore {
  String? data;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> write(String d) async => data = d;
}

void main() {
  group('InputTrigger', () {
    test('key trigger JSON round-trips and compares by code', () {
      const t = KeyTrigger(96);
      final back = InputTrigger.fromJson(t.toJson());
      expect(back, const KeyTrigger(96));
      expect(back, isNot(const KeyTrigger(97)));
    });

    test('axis trigger JSON round-trips and compares by axis+sign', () {
      const t = AxisTrigger(15, -1);
      final back = InputTrigger.fromJson(t.toJson());
      expect(back, const AxisTrigger(15, -1));
      expect(back, isNot(const AxisTrigger(15, 1)));
    });
  });

  group('ControllerProfile', () {
    test('bind makes a trigger drive exactly one action', () {
      final p = ControllerProfile(device: 'x');
      p.bind(GbaAction.a, const KeyTrigger(96));
      p.bind(GbaAction.b, const KeyTrigger(96)); // same trigger -> steals it
      expect(p.triggerFor(GbaAction.a), isNull);
      expect(p.triggerFor(GbaAction.b), const KeyTrigger(96));
      expect(p.actionFor(const KeyTrigger(96)), GbaAction.b);
    });

    test('JSON round-trips bindings', () {
      final p = ControllerProfile.defaults(device: 'Pad');
      final back = ControllerProfile.fromJson(p.toJson());
      expect(back.device, 'Pad');
      expect(back.triggerFor(GbaAction.a), p.triggerFor(GbaAction.a));
      expect(back.bindings.length, p.bindings.length);
    });

    test('defaults cover every action', () {
      final p = ControllerProfile.defaults();
      for (final a in GbaAction.values) {
        expect(p.triggerFor(a), isNotNull, reason: 'missing default for $a');
      }
    });
  });

  group('ControllerMappings', () {
    test('load seeds a default profile when storage is empty', () async {
      final m = ControllerMappings(_MemStore());
      await m.load();
      expect(m.defaultProfile.triggerFor(GbaAction.a), isNotNull);
      expect(m.knownDevices, contains(ControllerProfile.defaultName));
    });

    test('profileFor falls back to default for unknown devices', () async {
      final m = ControllerMappings(_MemStore());
      await m.load();
      expect(m.profileFor('Unknown Pad'), same(m.defaultProfile));
    });

    test('ensureProfile copies the default bindings for a new device', () async {
      final m = ControllerMappings(_MemStore());
      await m.load();
      final p = m.ensureProfile('Xbox Controller');
      expect(p.device, 'Xbox Controller');
      expect(p.triggerFor(GbaAction.a), m.defaultProfile.triggerFor(GbaAction.a));
      expect(m.profileFor('Xbox Controller'), same(p));
    });

    test('save then load round-trips device profiles', () async {
      final store = _MemStore();
      final m1 = ControllerMappings(store);
      await m1.load();
      m1.ensureProfile('Pad').bind(GbaAction.a, const AxisTrigger(0, 1));
      await m1.save();

      final m2 = ControllerMappings(store);
      await m2.load();
      expect(m2.knownDevices, contains('Pad'));
      expect(m2.profileFor('Pad').triggerFor(GbaAction.a), const AxisTrigger(0, 1));
    });
  });

  group('InputRouter', () {
    late ControllerMappings mappings;

    setUp(() async {
      mappings = ControllerMappings(_MemStore());
      await mappings.load();
    });

    RawInputEvent ev(InputTrigger t, bool pressed, [String dev = 'default']) =>
        RawInputEvent(device: dev, trigger: t, pressed: pressed);

    test('pressing A sets the A bit, releasing clears it', () {
      int? lastMask;
      final r = InputRouter(mappings, onKeys: (m) => lastMask = m);
      r.handle(ev(const KeyTrigger(96), true)); // A down
      expect(lastMask, GbaButton.a);
      r.handle(ev(const KeyTrigger(96), false)); // A up
      expect(lastMask, 0);
    });

    test('two buttons OR together', () {
      int mask = 0;
      final r = InputRouter(mappings, onKeys: (m) => mask = m);
      r.handle(ev(const KeyTrigger(96), true)); // A
      r.handle(ev(const KeyTrigger(19), true)); // Up (DPAD_UP)
      expect(mask & GbaButton.a, GbaButton.a);
      expect(mask & GbaButton.up, GbaButton.up);
    });

    test('fast-forward fires hold edges, not key changes', () {
      final ff = <bool>[];
      int keyCalls = 0;
      final r = InputRouter(mappings,
          onKeys: (_) => keyCalls++, onFastForward: ff.add);
      r.handle(ev(const KeyTrigger(99), true)); // X = fast-forward (default)
      r.handle(ev(const KeyTrigger(99), false));
      expect(ff, [true, false]);
      expect(keyCalls, 0);
    });

    test('menu fires once on the press edge', () {
      int menu = 0;
      final r = InputRouter(mappings, onMenu: () => menu++);
      r.handle(ev(const KeyTrigger(100), true)); // Y = menu (default)
      r.handle(ev(const KeyTrigger(100), true)); // autorepeat: no re-fire
      r.handle(ev(const KeyTrigger(100), false));
      expect(menu, 1);
    });

    test('unmapped input is ignored', () {
      int calls = 0;
      final r = InputRouter(mappings, onKeys: (_) => calls++);
      expect(r.handle(ev(const KeyTrigger(12345), true)), isNull);
      expect(calls, 0);
    });

    test('a device-specific profile overrides the default', () {
      mappings.ensureProfile('Pad').bind(GbaAction.a, const KeyTrigger(200));
      int? mask;
      final r = InputRouter(mappings, onKeys: (m) => mask = m);
      r.handle(ev(const KeyTrigger(200), true, 'Pad'));
      expect(mask, GbaButton.a);
    });

    test('reset clears held keys and fast-forward', () {
      int? mask;
      final ff = <bool>[];
      final r = InputRouter(mappings, onKeys: (m) => mask = m, onFastForward: ff.add);
      r.handle(ev(const KeyTrigger(96), true)); // A
      r.handle(ev(const KeyTrigger(99), true)); // FF
      r.reset();
      expect(mask, 0);
      expect(ff.last, false);
    });
  });
}
