// Characterization tests for EmulatorScreen against a fake core. These pin the
// screen's behaviour BEFORE the GameSession extraction (step 2c), so the
// refactor can be proven to change nothing: the same tests must still pass.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/gba_core.dart';
import 'package:gba_emu/emulator/save_states.dart';
import 'package:gba_emu/ui/emulator_screen.dart';
import 'package:gba_emu/ui/gamepad.dart';
import 'package:gba_emu/ui/theme.dart';
import 'package:path/path.dart' as p;

import 'fake_emu_core.dart';
import 'fake_library.dart';
import 'test_fonts.dart';

void main() {
  late Directory docs;
  late GameLibrary lib;
  late FakeEmuCore core;

  setUpAll(loadTestFonts);

  setUp(() async {
    docs = await useFakeDocs();
    lib = await GameLibrary.openAt(Directory(p.join(docs.path, 'gba')));
    core = FakeEmuCore();
    // The screen drives the vibration motor from cartridge rumble each tick;
    // no-op the method channel so it doesn't throw on the test host.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('gba_emu/rumble'), (_) async => null);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('gba_emu/rumble'), null);
    if (await docs.exists()) await docs.delete(recursive: true);
  });

  Future<GameFiles> make(String name, {bool auto = false}) =>
      addGame(lib, name, auto: auto);

  // Mounts the screen with the fake core and pumps until its async init (layout,
  // cheats, input mappings) settles. The game Ticker never idles, so we pump a
  // fixed number of times rather than pumpAndSettle.
  Future<void> pumpGame(WidgetTester tester, GameFiles game,
      {bool resume = false}) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(AppThemeMode.dark, Accent.orange),
        home: EmulatorScreen(
          game: game,
          resume: resume,
          coreFactory: () => core,
          hardware: const CartridgeHardware(0),
        ),
      ));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    await tester.pump();
  }

  testWidgets('starts the core on a title screen (no resume)', (tester) async {
    final game = await tester.runAsync(() => make('Zelda'));
    await pumpGame(tester, game!);

    // Loaded the ROM + battery save, then started the thread.
    expect(core.loaded, contains(game.rom.path));
    expect(core.loaded, contains(game.save.path));
    expect(core.started, isTrue);
    // No auto-save was loaded: this is a fresh title-screen start.
    expect(core.requestsOf(GbaCmd.loadState), isEmpty);
  });

  testWidgets('resume loads the auto-save slot after starting', (tester) async {
    final game = await tester.runAsync(() => make('Saved', auto: true));
    await pumpGame(tester, game!, resume: true);

    expect(core.started, isTrue);
    final loads = core.requestsOf(GbaCmd.loadState).toList();
    expect(loads, hasLength(1));
    expect(loads.single.path,
        game.states.stateFile(SaveStateManager.autoSlot).path);
  });

  testWidgets('background pauses + auto-saves, foreground resumes, dups deduped',
      (tester) async {
    final game = await tester.runAsync(() => make('Life'));
    await pumpGame(tester, game!);
    final savesBefore = core.requestsOf(GbaCmd.saveState).length;

    // Backgrounding pauses the core and queues an auto-save (a save-state cmd).
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(core.pauseCount, 1);
    expect(core.requestsOf(GbaCmd.saveState).length, savesBefore + 1);

    // A second non-resumed state is deduped: no extra pause or save.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(core.pauseCount, 1);
    expect(core.requestsOf(GbaCmd.saveState).length, savesBefore + 1);

    // Returning to the foreground resumes.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(core.resumeCount, 1);
    // A second resumed is deduped.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(core.resumeCount, 1);
  });

  testWidgets('touch gamepad keys reach the core', (tester) async {
    final game = await tester.runAsync(() => make('Keys'));
    await pumpGame(tester, game!);

    final pad = tester.widget<GbaGamepad>(find.byType(GbaGamepad));
    pad.onKeysChanged(GbaButton.a | GbaButton.right);
    await tester.pump();
    expect(core.keys, GbaButton.a | GbaButton.right);

    pad.onKeysChanged(0);
    await tester.pump();
    expect(core.keys, 0);
  });

  testWidgets('fast-forward toggle changes core speed, then restores it',
      (tester) async {
    final game = await tester.runAsync(() => make('FF'));
    await pumpGame(tester, game!);
    expect(core.speed, 1.0);
    expect(core.unthrottled, isFalse);

    final pad = tester.widget<GbaGamepad>(find.byType(GbaGamepad));
    pad.onFastForward!(); // on
    await tester.pump();
    expect(core.speed != 1.0 || core.unthrottled, isTrue);

    pad.onFastForward!(); // off
    await tester.pump();
    expect(core.speed, 1.0);
    expect(core.unthrottled, isFalse);
  });

  testWidgets('leaving auto-saves before popping and restores the system bars',
      (tester) async {
    // Record SystemChrome UI-mode changes so we can assert the bars aren't
    // re-hidden on the way out (the _leaving fix).
    final uiModes = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setEnabledSystemUIMode') {
        uiModes.add(call.arguments as String);
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    final game = await tester.runAsync(() => make('Leave'));

    // Push the game over a placeholder so the system-back pop is observable.
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(AppThemeMode.dark, Accent.orange),
        home: Builder(builder: (context) {
          // Push the emulator once the first frame is up.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => EmulatorScreen(
                game: game!,
                coreFactory: () => core,
                hardware: const CartridgeHardware(0),
              ),
            ));
          });
          return const Scaffold(body: Text('library'));
        }),
      ));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });

    final savesBefore = core.requestsOf(GbaCmd.saveState).length;
    uiModes.clear();

    // System back button -> PopScope -> _leave (auto-save, restore bars, pop).
    await tester.runAsync(() async {
      await tester.binding.handlePopRoute();
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });

    expect(core.requestsOf(GbaCmd.saveState).length, savesBefore + 1,
        reason: 'auto-saved on leave');
    expect(uiModes, isNotEmpty);
    expect(uiModes.last, contains('edgeToEdge'),
        reason: 'bars restored, not re-hidden');
    expect(find.text('library'), findsOneWidget, reason: 'returned to library');
  });
}
