// Renders the generated default layout for each device profile to a PNG in
// build/previews/, so the layout can be reviewed without installing the APK.
// Not a pass/fail test — it draws with the real GamepadPainter and the game
// rect for context. Run: flutter test test/layout_preview_test.dart

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/ui/gamepad.dart';
import 'package:gba_emu/ui/gamepad_layout.dart';

const aspect = 240.0 / 160.0;

class _Case {
  const _Case(this.name, this.size, this.safe, this.orientation);
  final String name;
  final Size size;
  final EdgeInsets safe;
  final Orientation orientation;
}

final _cases = <_Case>[
  const _Case('phone_portrait', Size(412, 915), EdgeInsets.only(top: 28, bottom: 24),
      Orientation.portrait),
  const _Case('phone_landscape', Size(915, 412),
      EdgeInsets.only(left: 28, right: 28, bottom: 16), Orientation.landscape),
  const _Case('phone_landscape_cutout', Size(915, 412),
      EdgeInsets.only(left: 40, top: 40, right: 24, bottom: 16), Orientation.landscape),
  const _Case('small_portrait', Size(360, 640), EdgeInsets.only(bottom: 48),
      Orientation.portrait),
  const _Case('small_landscape', Size(640, 360),
      EdgeInsets.only(left: 16, right: 16, bottom: 16), Orientation.landscape),
  const _Case('tablet_portrait', Size(800, 1280), EdgeInsets.only(top: 24, bottom: 24),
      Orientation.portrait),
  const _Case('tablet_landscape', Size(1280, 800),
      EdgeInsets.only(left: 24, right: 24, bottom: 16), Orientation.landscape),
];

void main() {
  final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFFFF991C), brightness: Brightness.dark);

  setUpAll(() async {
    // Real text in the renders instead of the Ahem test font's blocks.
    final bytes = File('test/fonts/Roboto-Regular.ttf').readAsBytesSync();
    await (FontLoader('Roboto')..addFont(Future.value(ByteData.view(bytes.buffer))))
        .load();
  });

  testWidgets('render default layout previews', (tester) async {
    final dir = Directory('build/previews')..createSync(recursive: true);

    for (final c in _cases) {
      final layout = GamepadLayout.defaultFor(c.size, c.safe, c.orientation, aspect);
      final game = GamepadLayout.gameRect(c.size, c.safe, c.orientation, aspect);
      final key = GlobalKey();

      tester.view.physicalSize = c.size;
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MediaQuery(
            data: MediaQueryData(size: c.size),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Stack(children: [
                const Positioned.fill(child: ColoredBox(color: Colors.black)),
                // Game area, for context.
                Positioned.fromRect(
                  rect: game,
                  child: Container(
                    color: const Color(0xFF14202A),
                    alignment: Alignment.center,
                    child: const Text('GAME',
                        style: TextStyle(
                            color: Colors.white24, fontSize: 18, fontFamily: 'Roboto')),
                  ),
                ),
                Positioned.fill(
                  child: CustomPaint(
                    painter: GamepadPainter(
                      layout: layout,
                      colors: scheme,
                      opacity: 0.85,
                      gameRect: game,
                      fontFamily: 'Roboto',
                    ),
                  ),
                ),
              ]),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        final boundary = key.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 1.0);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        File('${dir.path}/${c.name}.png').writeAsBytesSync(bytes!.buffer.asUint8List());
      });
    }

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    expect(true, isTrue);
  });
}
