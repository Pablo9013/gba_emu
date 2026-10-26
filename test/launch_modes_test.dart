// Resume / Start launch modes: the Jump-back-in card buttons, the row tap
// fallback, the ⋮ menu items, and the Start confirmation.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/save_states.dart';
import 'package:gba_emu/main.dart' show LibraryScreen;
import 'package:gba_emu/ui/gamepad_layout.dart';
import 'package:gba_emu/ui/theme.dart';
import 'package:path/path.dart' as p;

import 'fake_library.dart';
import 'test_fonts.dart';

void main() {
  late Directory docs;
  late GameLibrary lib;
  final launches = <({String name, bool resume})>[];

  setUpAll(loadTestFonts);
  setUp(() async {
    docs = await useFakeDocs();
    lib = await GameLibrary.openAt(Directory(p.join(docs.path, 'gba')));
    launches.clear();
  });
  tearDown(() async {
    if (await docs.exists()) await docs.delete(recursive: true);
  });

  Future<GameFiles> make(String name, {bool auto = false}) async {
    final rom = File(p.join(docs.path, 'gba', 'roms', '$name.gba'));
    await rom.writeAsBytes([0]);
    final g = lib.filesFor(rom);
    if (auto) await g.states.stateFile(SaveStateManager.autoSlot).writeAsBytes([1]);
    return g;
  }

  Future<void> pumpLib(WidgetTester tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildTheme(AppThemeMode.dark, Accent.orange),
      home: LibraryScreen(
        settings: LayoutSettings(),
        repo: LayoutRepository(FileLayoutStore()),
        onSettingsChanged: () {},
        onReturnFromGame: () async {},
        launchOverride: (game, {required bool resume}) async =>
            launches.add((name: game.name, resume: resume)),
      ),
    ));
    // The library load has several dart:io awaits; pump inside runAsync so each
    // continuation runs and the file I/O completes before we interact.
    await tester.runAsync(() async {
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump();
      }
    });
    await tester.pump();
  }

  testWidgets('Jump-back-in Resume launches resume=true', (tester) async {
    await tester.runAsync(() => make('Saved', auto: true));
    await pumpLib(tester);

    await tester.tap(find.text('Resume'));
    await tester.pumpAndSettle();
    expect(launches, [(name: 'Saved', resume: true)]);
  });

  testWidgets('Jump-back-in Start confirms (auto exists) then starts', (tester) async {
    await tester.runAsync(() => make('Saved', auto: true));
    await pumpLib(tester);

    await tester.tap(find.text('Start'));
    await tester.pumpAndSettle();
    // Confirmation shows because a resume point exists.
    expect(find.text('Start from the title screen?'), findsOneWidget);
    expect(launches, isEmpty); // not launched yet

    await tester.tap(find.widgetWithText(FilledButton, 'Start'));
    await tester.pumpAndSettle();
    expect(launches, [(name: 'Saved', resume: false)]);
  });

  testWidgets('Jump-back-in Start cancel does not launch', (tester) async {
    await tester.runAsync(() => make('Saved', auto: true));
    await pumpLib(tester);

    await tester.tap(find.text('Start'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(launches, isEmpty);
  });

  testWidgets('row tap with no auto state starts (resume=false, no confirm)',
      (tester) async {
    await tester.runAsync(() => make('Fresh')); // no auto -> no jump card
    await pumpLib(tester);
    expect(find.text('Resume'), findsNothing); // no jump card at all

    await tester.tap(find.text('Fresh'));
    await tester.pumpAndSettle();
    expect(find.text('Start from the title screen?'), findsNothing); // no confirm
    expect(launches, [(name: 'Fresh', resume: false)]);
  });

  testWidgets('row tap with an auto state resumes', (tester) async {
    // A single auto game: the row tap should resume.
    await tester.runAsync(() => make('Saved', auto: true));
    await pumpLib(tester);

    // The name appears in the jump card (not tappable) and the row below it;
    // tap the row (last occurrence) — its onTap should resume.
    await tester.tap(find.text('Saved').last);
    await tester.pumpAndSettle();
    expect(launches, [(name: 'Saved', resume: true)]);
  });

  testWidgets('⋮ menu shows Resume only when an auto state exists', (tester) async {
    await tester.runAsync(() => make('Fresh')); // no auto
    await pumpLib(tester);

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('Start from title screen'), findsOneWidget);
    expect(find.text('Resume'), findsNothing); // hidden without an auto state
  });

  testWidgets('⋮ menu includes Resume when an auto state exists', (tester) async {
    await tester.runAsync(() => make('Saved', auto: true));
    await pumpLib(tester);

    // Before opening the menu, only the jump card's Resume button exists.
    expect(find.text('Resume'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('Start from title screen'), findsOneWidget);
    expect(find.text('Resume'), findsNWidgets(2)); // jump button + menu item
  });
}
