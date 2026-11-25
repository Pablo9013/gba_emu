// Step 3: library entry points + two-game picker for a link session.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/main.dart' show LibraryScreen;
import 'package:gba_emu/ui/gamepad_layout.dart';
import 'package:gba_emu/ui/theme.dart';
import 'package:path/path.dart' as p;

import 'fake_cloud_store.dart';
import 'fake_library.dart';
import 'test_fonts.dart';

void main() {
  late Directory docs;
  late GameLibrary lib;
  final linked = <({String a, String b})>[];

  setUpAll(loadTestFonts);
  setUp(() async {
    docs = await useFakeDocs();
    lib = await GameLibrary.openAt(Directory(p.join(docs.path, 'gba')));
    linked.clear();
  });
  tearDown(() async {
    if (await docs.exists()) await docs.delete(recursive: true);
  });

  Future<void> pumpLib(WidgetTester tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(AppThemeMode.dark, Accent.orange),
        home: LibraryScreen(
          settings: LayoutSettings(),
          repo: LayoutRepository(FileLayoutStore()),
          cloud: testCloudManager(),
          onSettingsChanged: () {},
          onReturnFromGame: () async {},
          linkLaunchOverride: (a, b) async =>
              linked.add((a: a.name, b: b.name)),
        ),
      ));
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump();
      }
    });
    await tester.pump();
  }

  // A library game's name as it appears in the picker's ListTile.
  Finder pickTile(String name) => find.widgetWithText(ListTile, name);

  testWidgets('the Link-two-games button is hidden with only one game',
      (tester) async {
    await tester.runAsync(() => addGame(lib, 'Alpha'));
    await pumpLib(tester);
    expect(find.byKey(const Key('linkTwoGames')), findsNothing);
    // (The two-game case is covered by the picking test below, which taps it.)
  });

  testWidgets('picking two games links them (second picker excludes the first)',
      (tester) async {
    await tester.runAsync(() => addGame(lib, 'Alpha'));
    await tester.runAsync(() => addGame(lib, 'Beta'));
    await pumpLib(tester);

    await tester.tap(find.byKey(const Key('linkTwoGames')));
    await tester.pumpAndSettle();
    // First picker lists both games; choose Alpha.
    expect(pickTile('Alpha'), findsOneWidget);
    expect(pickTile('Beta'), findsOneWidget);
    await tester.tap(pickTile('Alpha'));
    await tester.pumpAndSettle();

    // Second picker excludes Alpha; only Beta remains.
    expect(pickTile('Alpha'), findsNothing);
    expect(pickTile('Beta'), findsOneWidget);
    await tester.tap(pickTile('Beta'));
    await tester.pumpAndSettle();

    expect(linked, [(a: 'Alpha', b: 'Beta')]);
  });

  testWidgets('row menu "Link with another game…" pre-seeds the first game',
      (tester) async {
    await tester.runAsync(() => addGame(lib, 'Alpha'));
    await tester.runAsync(() => addGame(lib, 'Beta'));
    await pumpLib(tester);

    // Open the first row's ⋮ menu and choose "Link with another game…". Its
    // game becomes game 1; the picker then excludes it and offers the other.
    await tester.tap(find.byIcon(Icons.more_vert).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Link with another game…'));
    await tester.pumpAndSettle();

    // Whichever game the row was, it's pre-seeded (excluded); pick the other.
    final offered = pickTile('Alpha').evaluate().isNotEmpty ? 'Alpha' : 'Beta';
    final preseeded = offered == 'Alpha' ? 'Beta' : 'Alpha';
    await tester.tap(pickTile(offered));
    await tester.pumpAndSettle();

    expect(linked, [(a: preseeded, b: offered)]);
  });
}
