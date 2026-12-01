// Step 4: LinkedEmulatorScreen behaviour against two fake cores + a fake link.
// (Two real cores need the native bridge, so the layout is only exercised; the
// link/switch/audio/input/leave logic is what's asserted.)

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/gba_core.dart';
import 'package:gba_emu/emulator/save_backup.dart';
import 'package:gba_emu/ui/gamepad.dart';
import 'package:gba_emu/ui/linked_emulator_screen.dart';
import 'package:gba_emu/ui/theme.dart';
import 'package:path/path.dart' as p;

import 'fake_emu_core.dart';
import 'fake_library.dart';
import 'test_fonts.dart';

void main() {
  late Directory docs;
  late GameLibrary lib;
  late SaveBackupStore backups;
  final cores = <FakeEmuCore>[]; // [0] = game A (player 0), [1] = game B

  setUpAll(loadTestFonts);
  setUp(() async {
    docs = await useFakeDocs();
    lib = await GameLibrary.openAt(Directory(p.join(docs.path, 'gba')));
    backups = SaveBackupStore(Directory(p.join(docs.path, 'backups')));
    cores.clear();
  });
  tearDown(() async {
    if (await docs.exists()) await docs.delete(recursive: true);
  });

  // Game A's and B's fake cores (once both sessions exist).
  FakeEmuCore coreA() => cores[0];
  FakeEmuCore coreB() => cores[1];

  Future<(GameFiles, GameFiles)> twoGames() async {
    final a = await addGame(lib, 'Alpha');
    final b = await addGame(lib, 'Beta');
    // Seed non-empty battery saves so the pre-session backup has something.
    await a.save.writeAsBytes(Uint8List.fromList([1, 2, 3]));
    await b.save.writeAsBytes(Uint8List.fromList([4, 5, 6]));
    return (a, b);
  }

  Future<void> pumpLinked(WidgetTester tester, GameFiles a, GameFiles b) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(AppThemeMode.dark, Accent.orange),
        home: LinkedEmulatorScreen(
          gameA: a,
          gameB: b,
          backupStore: backups,
          coreFactory: () {
            final c = FakeEmuCore();
            cores.add(c);
            return c;
          },
        ),
      ));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    await tester.pump();
  }

  testWidgets('links the two cores, backs up both saves, mutes the inactive game',
      (tester) async {
    final (a, b) = await tester.runAsync(twoGames) as (GameFiles, GameFiles);
    await pumpLinked(tester, a, b);

    expect(cores, hasLength(2));
    expect(coreA().started && coreB().started, isTrue);

    // Linked: A is player 0 (clock owner), B is player 1.
    expect(coreA().link, isNotNull);
    expect(coreA().playerId, 0);
    expect(coreB().playerId, 1);

    // Only the active game (A) plays sound.
    expect(coreA().audioMuted, isFalse);
    expect(coreB().audioMuted, isTrue);

    // Both battery saves were backed up before the session. (Reading them is
    // real dart:io, so it must run inside runAsync in a widget test.)
    await tester.runAsync(() async {
      expect(await backups.list(a.id), hasLength(1));
      expect(await backups.list(b.id), hasLength(1));
      expect((await backups.list(a.id)).single.label, contains('Beta'));
    });
  });

  testWidgets('Switch flips which game is active (and which is muted)',
      (tester) async {
    final (a, b) = await tester.runAsync(twoGames) as (GameFiles, GameFiles);
    await pumpLinked(tester, a, b);
    expect(coreA().audioMuted, isFalse);

    await tester.tap(find.text('Switch'));
    await tester.pump();
    expect(coreA().audioMuted, isTrue);
    expect(coreB().audioMuted, isFalse);
  });

  testWidgets('touch input drives the active game and follows a switch',
      (tester) async {
    final (a, b) = await tester.runAsync(twoGames) as (GameFiles, GameFiles);
    await pumpLinked(tester, a, b);

    final pad = tester.widget<GbaGamepad>(find.byType(GbaGamepad));
    pad.onKeysChanged(GbaButton.a);
    await tester.pump();
    expect(coreA().keys, GbaButton.a);
    expect(coreB().keys, 0);

    await tester.tap(find.text('Switch'));
    await tester.pump();
    // Re-read the gamepad (it's rebuilt with the new active callback).
    tester.widget<GbaGamepad>(find.byType(GbaGamepad)).onKeysChanged(GbaButton.b);
    await tester.pump();
    expect(coreB().keys, GbaButton.b);
  });

  testWidgets('double-tap the active screen toggles the both-games view',
      (tester) async {
    final (a, b) = await tester.runAsync(twoGames) as (GameFiles, GameFiles);
    await pumpLinked(tester, a, b);

    // Focus mode: gamepad, no both-view exit control yet.
    expect(find.byType(GbaGamepad), findsOneWidget);
    expect(find.byKey(const ValueKey('both-view-exit')), findsNothing);

    // Double-tap the active screen -> both-view: the exit control appears and the
    // gamepad stays (now overlaid on both games). (Invoke the handler directly;
    // simulating a double-tap leaves a pending gesture timer that trips the test
    // binding's dispose-time invariants.)
    tester
        .widget<GestureDetector>(find.byKey(const ValueKey('both-view-toggle')))
        .onDoubleTap!
        .call();
    await tester.pump();
    expect(find.byKey(const ValueKey('both-view-exit')), findsOneWidget);
    expect(find.byType(GbaGamepad), findsOneWidget);

    // The exit control returns to the normal (single-game) view.
    await tester.tap(find.byKey(const ValueKey('both-view-exit')));
    await tester.pump();
    expect(find.byKey(const ValueKey('both-view-exit')), findsNothing);
  });

  testWidgets('leaving auto-saves both games and tears down the link',
      (tester) async {
    final (a, b) = await tester.runAsync(twoGames) as (GameFiles, GameFiles);

    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(AppThemeMode.dark, Accent.orange),
        home: Builder(builder: (context) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => LinkedEmulatorScreen(
                gameA: a,
                gameB: b,
                backupStore: backups,
                coreFactory: () {
                  final c = FakeEmuCore();
                  cores.add(c);
                  return c;
                },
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

    final link = coreA().link!;
    await tester.runAsync(() async {
      await tester.binding.handlePopRoute(); // system back -> _leave
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });

    expect(coreA().requestsOf(GbaCmd.saveState), hasLength(1), reason: 'A auto-saved');
    expect(coreB().requestsOf(GbaCmd.saveState), hasLength(1), reason: 'B auto-saved');
    expect(link.disposed, isTrue, reason: 'link torn down');
    expect(find.text('library'), findsOneWidget);
  });
}
