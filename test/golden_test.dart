// Renders the redesigned screens with the real bundled fonts and writes them to
// build/goldens/*.png for review. Uses toImage (not matchesGoldenFile) so the
// output is deterministic to produce and easy to inspect; font anti-aliasing
// differs across platforms, which would make committed pixel goldens brittle.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/game_library.dart';
import 'package:gba_emu/emulator/save_states.dart';
import 'package:gba_emu/main.dart' show LibraryScreen;
import 'package:gba_emu/ui/gamepad.dart';
import 'package:gba_emu/ui/gamepad_layout.dart';
import 'package:gba_emu/ui/settings_screen.dart';
import 'package:gba_emu/ui/theme.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'test_fonts.dart';

class _FakePaths extends PathProviderPlatform {
  _FakePaths(this.docs);
  final String docs;
  @override
  Future<String?> getApplicationDocumentsPath() async => docs;
  @override
  Future<String?> getApplicationSupportPath() async => docs;
  @override
  Future<String?> getTemporaryPath() async => docs;
}

void main() {
  late Directory tmp;
  final outDir = Directory('build/goldens')..createSync(recursive: true);

  setUpAll(() async {
    await loadTestFonts();
    tmp = await Directory.systemTemp.createTemp('gba_golden');
    PathProviderPlatform.instance = _FakePaths(tmp.path);
    // A small fake library: a plain game, a patched game, and one with a
    // resumable auto state (drives the Jump-back-in card).
    final lib = await GameLibrary.openAt(Directory(p.join(tmp.path, 'gba')));
    Future<GameFiles> make(String name, {bool patched = false, bool auto = false}) async {
      final rom = File(p.join(tmp.path, 'gba', 'roms', '$name.gba'));
      await rom.writeAsBytes([0]);
      final g = lib.filesFor(rom);
      if (patched) await g.patchMarker.writeAsString('');
      if (auto) await g.states.stateFile(SaveStateManager.autoSlot).writeAsBytes([1]);
      return g;
    }

    await make('Pocket Monsters Blue', auto: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await make('Metroid Fusion');
    await make('Zelda — Rocket Hack', patched: true);
  });

  tearDownAll(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> capture(WidgetTester tester, String name, Size size, Widget app,
      {double textScale = 1.0}) async {
    final key = GlobalKey();
    await tester.runAsync(() async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MediaQuery(
          data: MediaQueryData(size: size, textScaler: TextScaler.linear(textScale)),
          child: RepaintBoundary(key: key, child: app)));
      // Let any async library load + layout settle.
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump();
      }
      final boundary = key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 2.0);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      File(p.join(outDir.path, '$name.png'))
          .writeAsBytesSync(bytes!.buffer.asUint8List());
    });
  }

  Widget libraryApp(AppThemeMode mode, Accent accent) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(AppThemeMode.light, accent),
        darkTheme: buildTheme(AppThemeMode.dark, accent),
        themeMode: mode.isDark ? ThemeMode.dark : ThemeMode.light,
        home: LibraryScreen(
          settings: LayoutSettings(themeMode: mode, accent: accent),
          repo: LayoutRepository(FileLayoutStore()),
          onSettingsChanged: () {},
          onReturnFromGame: () async {},
        ),
      );

  Widget settingsApp(AppThemeMode mode, Accent accent) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(mode, accent),
        home: Builder(builder: (context) {
          return FutureBuilder<GameLibrary>(
            future: GameLibrary.open(),
            builder: (context, snap) => snap.hasData
                ? SettingsScreen(
                    library: snap.data!,
                    settings: LayoutSettings(themeMode: mode, accent: accent),
                    onChanged: () {},
                    onAbout: () {},
                    onControls: () {},
                    version: 'v0.6.0',
                  )
                : const SizedBox(),
          );
        }),
      );

  const phone = Size(412, 915);

  testWidgets('library 360dp text1.3', (t) => capture(t, 'library_360_scale13',
      const Size(360, 740), libraryApp(AppThemeMode.dark, Accent.orange), textScale: 1.3));
  testWidgets('library dark/orange', (t) => capture(t, 'library_dark_orange', phone, libraryApp(AppThemeMode.dark, Accent.orange)));
  testWidgets('library light/orange', (t) => capture(t, 'library_light_orange', phone, libraryApp(AppThemeMode.light, Accent.orange)));
  testWidgets('library dark/purple', (t) => capture(t, 'library_dark_purple', phone, libraryApp(AppThemeMode.dark, Accent.purple)));
  testWidgets('settings dark', (t) => capture(t, 'settings_dark', phone, settingsApp(AppThemeMode.dark, Accent.orange)));
  testWidgets('settings light', (t) => capture(t, 'settings_light', phone, settingsApp(AppThemeMode.light, Accent.green)));

  testWidgets('in-game portrait controls', (t) async {
    const size = phone;
    const safe = EdgeInsets.only(top: 28, bottom: 24);
    final layout = GamepadLayout.defaultFor(size, safe, Orientation.portrait, GamepadLayout.gbaAspect);
    final game = GamepadLayout.gameRect(size, safe, Orientation.portrait, GamepadLayout.gbaAspect);
    const accent = Accent.orange;
    await capture(t, 'ingame_portrait', size, Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(children: [
        const Positioned.fill(child: ColoredBox(color: Colors.black)),
        Positioned.fromRect(
          rect: game,
          child: Container(
            color: const Color(0xFF14202A), // plain rect, square corners, no border
            alignment: Alignment.center,
            child: const Text('GAME',
                style: TextStyle(color: Colors.white24, fontSize: 18, fontFamily: bodyFont)),
          ),
        ),
        Positioned.fill(
          child: CustomPaint(
            painter: GamepadPainter(
                layout: layout, accent: accent.main, tint: accent.tint, opacity: 0.95, gameRect: game),
          ),
        ),
      ]),
    ));
  });
}
