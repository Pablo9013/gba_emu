// On-screen GBA gamepad with real multi-touch: each finger is tracked
// separately, so you can hold the D-pad and press A/B at the same time,
// and slide a finger across buttons (or around the D-pad) without lifting it.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../emulator/gba_core.dart';

class GbaGamepad extends StatefulWidget {
  const GbaGamepad({super.key, required this.onKeysChanged});

  /// Called with the OR of all held GbaButton bits whenever it changes.
  final ValueChanged<int> onKeysChanged;

  @override
  State<GbaGamepad> createState() => _GbaGamepadState();
}

class _Button {
  _Button(this.mask, this.label, this.shape);
  final int mask;
  final String label;
  final Rect shape; // drawn as an oval/pill inside this rect
}

class _Layout {
  _Layout(Size size) {
    final unit = math.min(size.width / 2, size.height) / 3.2;
    final midY = size.height * 0.48;

    dpadCenter = Offset(size.width * 0.24, midY);
    dpadRadius = unit * 1.05;

    final abX = size.width * 0.77;
    final r = unit * 0.5;
    buttons = [
      _Button(GbaButton.a, 'A',
          Rect.fromCircle(center: Offset(abX + unit * 0.55, midY - unit * 0.35), radius: r)),
      _Button(GbaButton.b, 'B',
          Rect.fromCircle(center: Offset(abX - unit * 0.55, midY + unit * 0.35), radius: r)),
      _Button(GbaButton.l, 'L',
          Rect.fromLTWH(12, 8, unit * 1.9, unit * 0.62)),
      _Button(GbaButton.r, 'R',
          Rect.fromLTWH(size.width - 12 - unit * 1.9, 8, unit * 1.9, unit * 0.62)),
      _Button(GbaButton.select, 'SELECT',
          Rect.fromCenter(center: Offset(size.width / 2 - unit * 0.8, size.height - unit * 0.55),
              width: unit * 1.3, height: unit * 0.42)),
      _Button(GbaButton.start, 'START',
          Rect.fromCenter(center: Offset(size.width / 2 + unit * 0.8, size.height - unit * 0.55),
              width: unit * 1.3, height: unit * 0.42)),
    ];
  }

  late final Offset dpadCenter;
  late final double dpadRadius;
  late final List<_Button> buttons;

  /// Buttons under one finger. Hit areas are a little larger than the drawing
  /// so near-misses still register, like on a real phone emulator.
  int hit(Offset point) {
    var mask = 0;
    final d = point - dpadCenter;
    if (d.distance <= dpadRadius * 1.35 && d.distance >= dpadRadius * 0.2) {
      // 8-way D-pad: a direction is on when the finger is within ~67° of it.
      final len = d.distance;
      if (d.dx > 0.38 * len) mask |= GbaButton.right;
      if (d.dx < -0.38 * len) mask |= GbaButton.left;
      if (d.dy > 0.38 * len) mask |= GbaButton.down;
      if (d.dy < -0.38 * len) mask |= GbaButton.up;
      return mask;
    }
    for (final b in buttons) {
      if (b.shape.inflate(b.shape.shortestSide * 0.25).contains(point)) {
        mask |= b.mask;
      }
    }
    return mask;
  }
}

class _GbaGamepadState extends State<GbaGamepad> {
  final Map<int, Offset> _fingers = {};
  int _keys = 0;
  _Layout? _layout;

  void _update() {
    final layout = _layout;
    if (layout == null) return;
    var keys = 0;
    for (final point in _fingers.values) {
      keys |= layout.hit(point);
    }
    if (keys == _keys) return;
    if (keys & ~_keys != 0) {
      HapticFeedback.selectionClick(); // a new button went down
    }
    setState(() => _keys = keys);
    widget.onKeysChanged(keys);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      _layout = _Layout(constraints.biggest);
      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          _fingers[e.pointer] = e.localPosition;
          _update();
        },
        onPointerMove: (e) {
          _fingers[e.pointer] = e.localPosition;
          _update();
        },
        onPointerUp: (e) {
          _fingers.remove(e.pointer);
          _update();
        },
        onPointerCancel: (e) {
          _fingers.remove(e.pointer);
          _update();
        },
        child: CustomPaint(
          size: constraints.biggest,
          painter: _GamepadPainter(_layout!, _keys, Theme.of(context).colorScheme),
        ),
      );
    });
  }
}

class _GamepadPainter extends CustomPainter {
  _GamepadPainter(this.layout, this.keys, this.colors);

  final _Layout layout;
  final int keys;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    final idle = Paint()..color = colors.onSurface.withValues(alpha: 0.14);
    final pressed = Paint()..color = colors.primary.withValues(alpha: 0.55);
    Paint fill(int mask) => keys & mask != 0 ? pressed : idle;

    // D-pad: a plus shape, each arm lit by its own direction.
    final c = layout.dpadCenter;
    final arm = layout.dpadRadius;
    final w = arm * 0.62;
    final radius = Radius.circular(w * 0.2);
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: c, width: w, height: w), radius), idle);
    void armRect(int mask, Rect r) => canvas.drawRRect(RRect.fromRectAndRadius(r, radius), fill(mask));
    armRect(GbaButton.up, Rect.fromLTRB(c.dx - w / 2, c.dy - arm, c.dx + w / 2, c.dy - w / 2));
    armRect(GbaButton.down, Rect.fromLTRB(c.dx - w / 2, c.dy + w / 2, c.dx + w / 2, c.dy + arm));
    armRect(GbaButton.left, Rect.fromLTRB(c.dx - arm, c.dy - w / 2, c.dx - w / 2, c.dy + w / 2));
    armRect(GbaButton.right, Rect.fromLTRB(c.dx + w / 2, c.dy - w / 2, c.dx + arm, c.dy + w / 2));

    for (final b in layout.buttons) {
      final rr = RRect.fromRectAndRadius(b.shape, Radius.circular(b.shape.shortestSide / 2));
      canvas.drawRRect(rr, fill(b.mask));
      final text = TextPainter(
        text: TextSpan(
          text: b.label,
          style: TextStyle(
            color: colors.onSurface.withValues(alpha: 0.8),
            fontSize: b.shape.shortestSide * (b.label.length > 1 ? 0.36 : 0.45),
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      text.paint(canvas, b.shape.center - Offset(text.width / 2, text.height / 2));
    }
  }

  @override
  bool shouldRepaint(_GamepadPainter old) => old.keys != keys || old.layout != layout;
}
