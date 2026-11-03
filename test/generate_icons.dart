// Generates the Android launcher icons from the approved SVG (assets/icon),
// reproduced with a CustomPainter so no external rasteriser is needed.
//
// Writes:
//   - legacy square PNGs (mipmap-*/ic_launcher.png + ic_launcher_round.png)
//   - adaptive foreground (mipmap-*/ic_launcher_foreground.png)
//   - monochrome layer for Android 13+ (mipmap-*/ic_launcher_monochrome.png)
//
// The adaptive-icon XML + background colour are committed separately.
// Run: flutter test test/generate_icons.dart
//
// The icon is a FIXED orange brand mark, independent of the app accent.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _orange = Color(0xFFFF991C);

enum _Mode { full, foreground, monochrome }

class _IconPainter extends CustomPainter {
  _IconPainter(this.mode);
  final _Mode mode;

  @override
  void paint(Canvas canvas, Size size) {
    // SVG viewBox is 320x320. For the adaptive foreground/monochrome the drawn
    // face must sit inside the 66% safe zone, so scale the artwork down a touch
    // and centre it; the legacy "full" icon fills the whole square.
    final k = size.width / 320.0;
    if (mode == _Mode.full) {
      canvas.scale(k);
    } else {
      // Face bbox is 204 wide x 180 tall, centred at (160,160). Scale it to
      // ~66% of the canvas so it sits inside the adaptive safe zone.
      const face = 0.66;
      final s = size.width * face / 204.0;
      canvas.translate(size.width / 2, size.height / 2);
      canvas.scale(s);
      canvas.translate(-160, -160); // centre the face
    }

    if (mode == _Mode.monochrome) {
      _paintMonochrome(canvas);
      return;
    }

    if (mode == _Mode.full) {
      canvas.drawRect(const Rect.fromLTWH(0, 0, 320, 320), Paint()..color = _orange);
    }
    // Black rounded gamepad face.
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(58, 70, 204, 180), const Radius.circular(56)),
        Paint()..color = Colors.black);
    _paintFeatures(canvas);
  }

  void _paintFeatures(Canvas canvas) {
    // D-pad (peach plus with a rounded stroke).
    final dpad = _dpadPath();
    final peach = Paint()..color = const Color(0xFFFFD9A8);
    canvas.drawPath(dpad, peach);
    canvas.drawPath(
        dpad,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 6
          ..strokeJoin = StrokeJoin.round
          ..color = const Color(0xFFFFD9A8));
    // Orange button.
    canvas.drawCircle(const Offset(208, 144), 20, Paint()..color = _orange);
    // White smile.
    canvas.drawPath(
        _smilePath(),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 12
          ..strokeCap = StrokeCap.round
          ..color = Colors.white);
  }

  // Single-colour silhouette: the face shape with the features punched out, so
  // the launcher can tint it for themed icons.
  void _paintMonochrome(Canvas canvas) {
    canvas.saveLayer(const Rect.fromLTWH(0, 0, 320, 320), Paint());
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(58, 70, 204, 180), const Radius.circular(56)),
        Paint()..color = Colors.white);
    final clear = Paint()..blendMode = BlendMode.clear;
    canvas.drawPath(_dpadPath(), clear);
    canvas.drawCircle(const Offset(208, 144), 20, clear);
    canvas.drawPath(
        _smilePath(),
        clear
          ..style = PaintingStyle.stroke
          ..strokeWidth = 12
          ..strokeCap = StrokeCap.round);
    canvas.restore();
  }

  Path _dpadPath() => Path()
    ..moveTo(108, 120)
    ..relativeLineTo(16, 0)
    ..relativeLineTo(0, 16)
    ..relativeLineTo(16, 0)
    ..relativeLineTo(0, 16)
    ..relativeLineTo(-16, 0)
    ..relativeLineTo(0, 16)
    ..relativeLineTo(-16, 0)
    ..relativeLineTo(0, -16)
    ..lineTo(92, 152)
    ..relativeLineTo(0, -16)
    ..relativeLineTo(16, 0)
    ..close();

  Path _smilePath() => Path()
    ..moveTo(122, 196)
    ..cubicTo(144, 218, 176, 218, 198, 196);

  @override
  bool shouldRepaint(covariant CustomPainter old) => false;
}

Future<void> _writePng(String path, int px, _Mode mode) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  _IconPainter(mode).paint(canvas, Size(px.toDouble(), px.toDouble()));
  final image = await recorder.endRecording().toImage(px, px);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  final f = File(path)..parent.createSync(recursive: true);
  f.writeAsBytesSync(bytes!.buffer.asUint8List());
}

void main() {
  test('generate launcher icons', () async {
    const res = 'android/app/src/main/res';
    // density -> (legacy 48dp px, adaptive 108dp px)
    const densities = {
      'mdpi': [48, 108],
      'hdpi': [72, 162],
      'xhdpi': [96, 216],
      'xxhdpi': [144, 324],
      'xxxhdpi': [192, 432],
    };
    for (final e in densities.entries) {
      final dir = '$res/mipmap-${e.key}';
      final legacy = e.value[0], adaptive = e.value[1];
      await _writePng('$dir/ic_launcher.png', legacy, _Mode.full);
      await _writePng('$dir/ic_launcher_round.png', legacy, _Mode.full);
      await _writePng('$dir/ic_launcher_foreground.png', adaptive, _Mode.foreground);
      await _writePng('$dir/ic_launcher_monochrome.png', adaptive, _Mode.monochrome);
    }
    // 512x512 hi-res icon for the Play Store listing (full square mark).
    await _writePng('docs/store-assets/play_icon_512.png', 512, _Mode.full);
    expect(File('$res/mipmap-xxxhdpi/ic_launcher.png').existsSync(), isTrue);
  });
}
