// Unit tests for GameSession against FakeEmuCore — the controller extracted from
// EmulatorScreen in step 2c. These prove the extracted logic directly (the
// screen's characterization tests prove the wiring is unchanged).

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/game_session.dart';
import 'package:gba_emu/emulator/gba_core.dart';
import 'package:gba_emu/emulator/save_states.dart';
import 'package:path/path.dart' as p;

import 'fake_emu_core.dart';
import 'fake_library.dart';

void main() {
  late Directory docs;
  late GameLibrary lib;
  late FakeEmuCore core;
  final toasts = <String>[];

  setUp(() async {
    docs = await useFakeDocs();
    lib = await GameLibrary.openAt(Directory(p.join(docs.path, 'gba')));
    core = FakeEmuCore();
    toasts.clear();
  });
  tearDown(() async {
    if (await docs.exists()) await docs.delete(recursive: true);
  });

  Future<GameSession> session(String name,
      {bool resume = false, bool auto = false}) async {
    final game = await addGame(lib, name, auto: auto);
    return GameSession(game,
        resume: resume, coreFactory: () => core, onToast: toasts.add);
  }

  group('start', () {
    test('loads ROM + save and starts the thread', () async {
      final s = await session('Zelda');
      s.start();
      expect(s.error, isNull);
      expect(core.loaded, [s.game.rom.path, s.game.save.path]);
      expect(core.started, isTrue);
      expect(core.requestsOf(GbaCmd.loadState), isEmpty);
    });

    test('resume loads the auto-save slot', () async {
      final s = await session('Saved', resume: true, auto: true);
      s.start();
      final loads = core.requestsOf(GbaCmd.loadState).toList();
      expect(loads, hasLength(1));
      expect(loads.single.path,
          s.game.states.stateFile(SaveStateManager.autoSlot).path);
    });

    test('a load failure sets error and stops', () async {
      core.loadResult = false;
      final s = await session('Broken');
      s.start();
      expect(s.error, contains('Could not load'));
      expect(core.started, isFalse);
    });
  });

  group('input', () {
    test('touch and controller keys are OR\'d to the core', () async {
      final s = await session('Keys');
      s.start();
      s.setTouchKeys(GbaButton.a);
      expect(core.keys, GbaButton.a);
      s.setControllerKeys(GbaButton.b);
      expect(core.keys, GbaButton.a | GbaButton.b);
      s.setTouchKeys(0); // release touch, controller still held
      expect(core.keys, GbaButton.b);
      s.setControllerKeys(0);
      expect(core.keys, 0);
    });

    test('keys are not pushed once the game failed to start', () async {
      core.loadResult = false;
      final s = await session('Dead');
      s.start();
      s.setTouchKeys(GbaButton.a);
      expect(core.keysHistory, isEmpty);
    });
  });

  group('app lifecycle', () {
    test('background auto-saves + pauses; foreground resumes; both deduped',
        () async {
      final s = await session('Life');
      s.start();

      s.onBackground();
      expect(core.pauseCount, 1);
      expect(core.requestsOf(GbaCmd.saveState), hasLength(1)); // auto-saved
      expect(s.isPaused, isTrue);

      s.onBackground(); // dedup
      expect(core.pauseCount, 1);
      expect(core.requestsOf(GbaCmd.saveState), hasLength(1));

      s.onForeground();
      expect(core.resumeCount, 1);
      expect(s.isPaused, isFalse);
      s.onForeground(); // dedup
      expect(core.resumeCount, 1);
    });
  });

  group('save states', () {
    test('saveState requests the right slot and toasts on completion', () async {
      final s = await session('Save');
      s.start();
      s.saveState(2);
      final req = core.requestsOf(GbaCmd.saveState).single;
      expect(req.path, s.game.states.stateFile(2).path);

      core.events.add(GbaEvent(req.id, GbaCmd.saveState, true, 0));
      s.drainEvents();
      expect(toasts, ['Saved to slot 2']);
    });

    test('a failed command toasts the failure message', () async {
      final s = await session('Load');
      s.start();
      s.loadState(1);
      final req = core.requestsOf(GbaCmd.loadState).single;
      core.events.add(GbaEvent(req.id, GbaCmd.loadState, false, 0)); // ok = 0
      s.drainEvents();
      expect(toasts, ['Could not load slot 1']);
    });

    test('autoSave targets the auto slot', () async {
      final s = await session('Auto');
      s.start();
      await s.autoSave();
      expect(core.requestsOf(GbaCmd.saveState).single.path,
          s.game.states.stateFile(SaveStateManager.autoSlot).path);
    });
  });

  test('dispose stops the core', () async {
    final s = await session('Bye');
    s.start();
    s.dispose();
    expect(core.disposed, isTrue);
  });
}
