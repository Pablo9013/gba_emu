// Video options (M4): scaling, GPU filters and GBA colour correction. Rendering
// runs entirely on the UI/raster side — it never touches the emulation thread,
// so a filter can't slow the game down.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../emulator/gba_core.dart';

const int _gbaW = GbaCore.screenWidth; // 240
const int _gbaH = GbaCore.screenHeight; // 160

/// How the 240x160 frame fills its on-screen area.
enum VideoScaling {
  fit('Fit'), // keep aspect ratio, fill the game area
  integer('Integer'); // largest whole multiple of 240x160 (sharpest pixels)

  const VideoScaling(this.label);
  final String label;

  static VideoScaling byName(String? n) =>
      values.firstWhere((v) => v.name == n, orElse: () => VideoScaling.fit);
}

/// The pixel filter applied when drawing the frame.
enum VideoFilter {
  sharp('Sharp'), // nearest-neighbour (default)
  smooth('Smooth'), // bilinear
  lcdGrid('LCD grid'), // dark grid around each pixel
  scanlines('Scanlines'); // darkened row gaps

  const VideoFilter(this.label);
  final String label;

  /// The two shader filters have an adjustable strength.
  bool get usesIntensity => this == VideoFilter.lcdGrid || this == VideoFilter.scanlines;
  bool get usesShader => usesIntensity;

  static VideoFilter byName(String? n) =>
      values.firstWhere((v) => v.name == n, orElse: () => VideoFilter.sharp);
}

/// A linear approximation of the GBA LCD's washed-out, slightly dark colours.
/// `ColorFilter.matrix` is linear so it can't reproduce the screen's gamma, but
/// it captures the desaturation + ~7% darkening. 4x5, channels 0..1 + offset.
const List<double> gbaColorMatrix = <double>[
  0.75, 0.14, 0.05, 0, 0, //
  0.11, 0.73, 0.09, 0, 0, //
  0.14, 0.17, 0.62, 0, 0, //
  0, 0, 0, 1, 0, //
];

/// The largest whole-multiple-of-(240x160) rectangle that fits in a region of
/// [regionLogical] logical pixels, measured in **physical** pixels (logical x
/// [dpr]), centred, returned in logical pixels relative to the region's
/// top-left. Working in physical pixels is what makes a ~412dp / 1080px phone
/// pick 4x rather than 1x. Always at least 1x. Pure + synchronous (unit-tested).
Rect integerScaleRect(Size regionLogical, double dpr,
    {int gbaW = _gbaW, int gbaH = _gbaH}) {
  final physW = regionLogical.width * dpr;
  final physH = regionLogical.height * dpr;
  final scale = math.max(1, math.min(physW ~/ gbaW, physH ~/ gbaH));
  final wPhys = (scale * gbaW).toDouble();
  final hPhys = (scale * gbaH).toDouble();
  final leftPhys = ((physW - wPhys) / 2).roundToDouble();
  final topPhys = ((physH - hPhys) / 2).roundToDouble();
  return Rect.fromLTWH(leftPhys / dpr, topPhys / dpr, wPhys / dpr, hPhys / dpr);
}

/// Snaps a rectangle's edges to whole physical pixels, so a nearest-neighbour
/// (Sharp) draw doesn't shimmer along the frame's edges.
Rect snapRectToPhysical(Rect r, double dpr) {
  double snap(double v) => (v * dpr).roundToDouble() / dpr;
  return Rect.fromLTRB(snap(r.left), snap(r.top), snap(r.right), snap(r.bottom));
}

/// The absolute draw rectangle for the frame inside its [region] for the given
/// [scaling] and device pixel ratio, aligned to whole physical pixels.
Rect videoDrawRect(Rect region, double dpr, VideoScaling scaling) {
  if (scaling != VideoScaling.integer) return snapRectToPhysical(region, dpr);
  final inner = integerScaleRect(region.size, dpr);
  final left = ((region.left + inner.left) * dpr).roundToDouble() / dpr;
  final top = ((region.top + inner.top) * dpr).roundToDouble() / dpr;
  return Rect.fromLTWH(left, top, inner.width, inner.height);
}

/// Loads and caches the fragment programs once per process.
class VideoShaders {
  VideoShaders._(this.scanlines, this.lcdGrid);

  final ui.FragmentProgram scanlines;
  final ui.FragmentProgram lcdGrid;

  static VideoShaders? _instance;
  static Future<VideoShaders>? _loading;

  static VideoShaders? get instance => _instance;

  static Future<VideoShaders> load() {
    if (_instance != null) return Future.value(_instance);
    return _loading ??= () async {
      final s = await ui.FragmentProgram.fromAsset('shaders/scanlines.frag');
      final g = await ui.FragmentProgram.fromAsset('shaders/lcd_grid.frag');
      return _instance = VideoShaders._(s, g);
    }();
  }

  ui.FragmentProgram? programFor(VideoFilter f) => switch (f) {
        VideoFilter.scanlines => scanlines,
        VideoFilter.lcdGrid => lcdGrid,
        _ => null,
      };
}

/// Draws a 240x160 [image] into its area with the chosen scaling, filter and
/// optional GBA colour correction. Used by the live game view and the Settings
/// preview, so what you see in Settings matches the game exactly.
class GameScreenPainter extends CustomPainter {
  GameScreenPainter({
    required this.image,
    required this.filter,
    required this.intensity,
    required this.colorCorrection,
    this.shaders,
  });

  final ui.Image image;
  final VideoFilter filter;
  final double intensity;
  final bool colorCorrection;
  final VideoShaders? shaders;

  @override
  void paint(Canvas canvas, Size size) {
    // The widget is already sized/placed at whole physical pixels (see
    // videoDrawRect); the painter just fills its bounds with the frame.
    final dst = Offset.zero & size;
    final src =
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
    final cf = colorCorrection ? const ColorFilter.matrix(gbaColorMatrix) : null;

    final program = filter.usesShader ? shaders?.programFor(filter) : null;
    if (program != null) {
      final sh = program.fragmentShader()
        ..setFloat(0, dst.width)
        ..setFloat(1, dst.height)
        ..setFloat(2, 0) // the shader's fragcoord origin is this widget's origin
        ..setFloat(3, 0)
        ..setFloat(4, intensity)
        ..setImageSampler(0, image);
      canvas.drawRect(dst, Paint()
        ..shader = sh
        ..colorFilter = cf);
    } else {
      // Sharp = nearest, Smooth = bilinear. (Shaders not loaded yet also land
      // here, falling back to a sharp draw until they are.)
      final fq = filter == VideoFilter.smooth ? FilterQuality.medium : FilterQuality.none;
      canvas.drawImageRect(image, src, dst, Paint()
        ..filterQuality = fq
        ..colorFilter = cf);
    }
  }

  @override
  bool shouldRepaint(GameScreenPainter old) =>
      !identical(old.image, image) ||
      old.filter != filter ||
      old.intensity != intensity ||
      old.colorCorrection != colorCorrection ||
      !identical(old.shaders, shaders);
}

/// A copyright-safe 240x160 test image for the Settings preview: colour bars
/// (shows colour correction) over a fine checkerboard (shows sharp/smooth and
/// the grid/scanline filters).
Future<ui.Image> buildVideoTestPattern() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const bars = <Color>[
    Colors.red, Colors.green, Colors.blue, Colors.yellow,
    Colors.cyan, Color(0xFFFF00FF), Colors.white, Color(0xFF888888),
  ];
  final bw = _gbaW / bars.length;
  for (var i = 0; i < bars.length; i++) {
    canvas.drawRect(Rect.fromLTWH(i * bw, 0, bw, _gbaH.toDouble()),
        Paint()..color = bars[i]);
  }
  // A 2px checkerboard block in the centre to reveal pixel-level filtering.
  const cell = 2.0;
  const cx = (_gbaW - 64) / 2, cy = (_gbaH - 64) / 2;
  final dark = Paint()..color = const Color(0xFF101010);
  for (var y = 0; y < 64 ~/ cell; y++) {
    for (var x = 0; x < 64 ~/ cell; x++) {
      if ((x + y).isEven) continue;
      canvas.drawRect(Rect.fromLTWH(cx + x * cell, cy + y * cell, cell, cell), dark);
    }
  }
  return recorder.endRecording().toImage(_gbaW, _gbaH);
}
