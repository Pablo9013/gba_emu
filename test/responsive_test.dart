// Responsiveness: the library and settings screens must not overflow and must
// keep the FAB + content on-screen across widths, orientations, text scales and
// game counts — regression guard for the "Add a game runs off-screen" bug.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/main.dart' show LibraryScreen;
import 'package:gba_emu/ui/gamepad_layout.dart';
import 'package:gba_emu/ui/settings_screen.dart';
import 'package:gba_emu/ui/theme.dart';

import 'fake_cloud_store.dart';
import 'fake_library.dart';
import 'test_fonts.dart';

void main() {
  late Directory docs;

  setUpAll(loadTestFonts);
  setUp(() async => docs = await useFakeDocs());
  tearDown(() async {
    if (await docs.exists()) await docs.delete(recursive: true);
  });

  // Mirrors the golden harness: pump inside runAsync (so the library's dart:io
  // load completes), then run the assertions there.
  Future<void> check(WidgetTester tester, Widget home, Size size, double scale,
      void Function() asserts) async {
    await tester.runAsync(() async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(AppThemeMode.dark, Accent.orange),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: home,
      ));
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump();
      }
      asserts();
    });
  }

  Widget library() => LibraryScreen(
        settings: LayoutSettings(),
        repo: LayoutRepository(FileLayoutStore()),
        cloud: testCloudManager(),
        onSettingsChanged: () {},
        onReturnFromGame: () async {},
      );

  Widget settings(GameLibrary lib) => SettingsScreen(
        library: lib,
        cloud: testCloudManager(),
        settings: LayoutSettings(),
        onChanged: () {},
        onAbout: () {},
        onControls: () {},
        version: 'v0.6.0',
      );

  void expectInside(WidgetTester tester, Finder f, Size size, String what) {
    final r = tester.getRect(f);
    expect(r.left, greaterThanOrEqualTo(-0.5), reason: '$what off left');
    expect(r.right, lessThanOrEqualTo(size.width + 0.5), reason: '$what off right');
    expect(r.top, greaterThanOrEqualTo(-0.5), reason: '$what off top');
    expect(r.bottom, lessThanOrEqualTo(size.height + 0.5), reason: '$what off bottom');
  }

  const sizes = {
    '320p': Size(320, 640),
    '360p': Size(360, 740),
    '412p': Size(412, 915),
    '600p': Size(600, 960),
    '412l': Size(915, 412), // landscape
  };
  const scales = [1.0, 1.3, 2.0];
  const counts = [0, 2, 30];

  group('library', () {
    for (final s in sizes.entries) {
      for (final scale in scales) {
        for (final count in counts) {
          testWidgets('${s.key} x$scale ${count}games', (tester) async {
            // File I/O must run in the real async zone, not the fake one.
            await tester.runAsync(() => seedGames(docs, count));
            await check(tester, library(), s.value, scale, () {
              expect(tester.takeException(), isNull, reason: 'layout overflow');
              // The FAB never scrolls and must always be fully on-screen.
              expectInside(tester, find.byKey(const Key('addGameFab')), s.value, 'FAB');
              // The search field is pinned at the top of the (scrollable) list.
              expect(find.text('Search your games'), findsOneWidget);
            });
          });
        }
      }
    }
  });

  group('settings', () {
    for (final s in sizes.entries) {
      for (final scale in scales) {
        testWidgets('${s.key} x$scale', (tester) async {
          late final GameLibrary lib;
          await tester.runAsync(() async => lib = await GameLibrary.open());
          await check(tester, settings(lib), s.value, scale, () {
            expect(tester.takeException(), isNull, reason: 'layout overflow');
            expect(find.text('Appearance'), findsOneWidget);
          });
        });
      }
    }
  });
}
