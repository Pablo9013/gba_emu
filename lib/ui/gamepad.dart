// On-screen GBA gamepad with real multi-touch: each finger is tracked
// separately, so you can hold the D-pad and press A/B at the same time, and
// slide a finger across buttons (or around the D-pad) without lifting it.
//
// Controls, their positions and sizes come from a GamepadLayout (see
// gamepad_layout.dart), so the layout editor can move/resize everything. On top
// of the GBA buttons it also hosts on-screen fast-forward and menu buttons,
// which fire once on the press edge.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../emulator/gba_core.dart';
import 'gamepad_layout.dart';
import 'theme.dart';

class GbaGamepad extends StatefulWidget {
  const GbaGamepad({
    super.key,
    required this.layout,
    required this.onKeysChanged,
    this.onFastForward,
    this.onMenu,
    this.opacity = 0.5,
    this.haptics = true,
    this.gameRect,
  });

  final GamepadLayout layout;

  /// The game image's rect, so controls forced over it can be drawn dimmer.
  final Rect? gameRect;

  /// Called with the OR of all held GbaButton bits whenever it changes.
  final ValueChanged<int> onKeysChanged;

  /// Press-edge callbacks for the on-screen app-action buttons.
  final VoidCallback? onFastForward;
  final VoidCallback? onMenu;

  final double opacity;
  final bool haptics;

  @override
  State<GbaGamepad> createState() => _GbaGamepadState();
}

class _GbaGamepadState extends State<GbaGamepad> {
  final Map<int, Offset> _fingers = {};
  int _keys = 0;
  Set<ControlId> _pressed = {};
  Size _size = Size.zero;

  /// Computes the GBA mask and the set of pressed controls for all fingers.
  (int, Set<ControlId>) _evaluate() {
    var mask = 0;
    final pressed = <ControlId>{};
    for (final point in _fingers.values) {
      for (final id in ControlId.values) {
        final spec = widget.layout.controls[id];
        if (spec == null) continue;
        if (id == ControlId.dpad) {
          final dirs = _dpadDirections(point, spec.rectIn(_size, id.shape));
          if (dirs != 0) {
            mask |= dirs;
            pressed.add(id);
          }
        } else if (spec.hitContains(point, _size, id.shape)) {
          // Hit area is the drawn shape grown to >=48dp (a circle for round
          // controls); the default layout keeps hit areas from overlapping, so
          // a finger hits one button.
          pressed.add(id);
          final bit = id.gbaBit;
          if (bit != null) mask |= bit;
        }
      }
    }
    return (mask, pressed);
  }

  /// 8-way D-pad: a direction is on when the finger is within ~67° of it.
  int _dpadDirections(Offset point, Rect rect) {
    final center = rect.center;
    final radius = rect.width / 2;
    final d = point - center;
    final len = d.distance;
    if (len > radius * 1.35 || len < radius * 0.2) return 0;
    var mask = 0;
    if (d.dx > 0.38 * len) mask |= GbaButton.right;
    if (d.dx < -0.38 * len) mask |= GbaButton.left;
    if (d.dy > 0.38 * len) mask |= GbaButton.down;
    if (d.dy < -0.38 * len) mask |= GbaButton.up;
    return mask;
  }

  void _update() {
    final (mask, pressed) = _evaluate();

    // Press-edge app actions + haptics for any newly pressed control.
    final newlyPressed = pressed.difference(_pressed);
    if (newlyPressed.isNotEmpty && widget.haptics) {
      HapticFeedback.selectionClick();
    }
    if (newlyPressed.contains(ControlId.fastForward)) widget.onFastForward?.call();
    if (newlyPressed.contains(ControlId.menu)) widget.onMenu?.call();

    final keysChanged = mask != _keys;
    setState(() {
      _keys = mask;
      _pressed = pressed;
    });
    if (keysChanged) widget.onKeysChanged(mask);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      _size = constraints.biggest;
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
          painter: GamepadPainter(
            layout: widget.layout,
            keys: _keys,
            pressed: _pressed,
            opacity: widget.opacity,
            gameRect: widget.gameRect,
            accent: context.c.accent,
            tint: context.c.tint,
          ),
        ),
      );
    });
  }
}

/// Paints the controls of a [GamepadLayout]. Shared by play and the editor.
/// The "Playful" look: dark plastic D-pad with grey direction triangles, an
/// accent A and a soft-tint B, dark pills for L/R and Start/Select, and outlined
/// black circles for the » / ≡ system actions.
class GamepadPainter extends CustomPainter {
  GamepadPainter({
    required this.layout,
    required this.accent,
    required this.tint,
    this.keys = 0,
    this.pressed = const {},
    this.opacity = 0.85,
    this.gameRect,
    this.selected,
  });

  final GamepadLayout layout;
  final Color accent;
  final Color tint;
  final int keys;
  final Set<ControlId> pressed;
  final double opacity;
  final Rect? gameRect; // if set, controls over it are drawn dimmer
  final ControlId? selected; // highlighted in the editor

  // Fixed control plastic colours (independent of theme / accent). Chosen to
  // read clearly on a black game background.
  static const Color _dark = Color(0xFF262626);
  static const Color _darkPressed = Color(0xFF3A3A3A);
  static const Color _triangle = Color(0xFFBDBDBD); // d-pad arrows + L/R labels
  static const Color _ssLabel = Color(0xFFD4D4D4); // Start / Select text
  static const Color _sysOutline = Color(0xFF4D4D4D);
  static const Color _sysIcon = Color(0xFFD4D4D4);

  /// How much to fade a control that sits over the game image (last-resort
  /// overlap on tight landscape screens) so the game still reads through it.
  static const double _overlapDim = 0.5;

  double _alpha = 1.0; // current control's opacity * overlap dim

  Color _o(Color base) => base.withValues(alpha: base.a * _alpha);

  @override
  void paint(Canvas canvas, Size size) {
    for (final id in ControlId.values) {
      final spec = layout.controls[id];
      if (spec == null) continue;
      final rect = spec.rectIn(size, id.shape);
      _alpha = (gameRect != null && rect.overlaps(gameRect!))
          ? opacity * _overlapDim
          : opacity;
      final down = pressed.contains(id);
      switch (id) {
        case ControlId.dpad:
          _paintDpad(canvas, rect);
        case ControlId.a:
          _paintFace(canvas, rect, 'A', accent, down);
        case ControlId.b:
          _paintFace(canvas, rect, 'B', tint, down);
        case ControlId.l:
        case ControlId.r:
          _paintPill(canvas, rect, id.label, headingFont, FontWeight.w600,
              _triangle, 0.44, down);
        case ControlId.start:
        case ControlId.select:
          _paintPill(canvas, rect, id.label, bodyFont, FontWeight.w800, _ssLabel,
              0.5, down);
        case ControlId.fastForward:
        case ControlId.menu:
          _paintSystem(canvas, id, rect, down);
      }
      if (id == selected) _paintSelection(canvas, rect);
    }
  }

  // Four dark arms (outer corners rounded 14px) each with a grey direction
  // triangle, over a plain centre square. Pressed arms brighten.
  void _paintDpad(Canvas canvas, Rect rect) {
    final cx = rect.center.dx, cy = rect.center.dy;
    final d = rect.shortestSide;
    final arm = d / 2; // half-extent
    final w = d * 0.36; // bar thickness
    final r = Radius.circular(math.min(14.0, w / 2));
    final tri = Paint()..color = _o(_triangle);

    Paint fill(int bit) => Paint()..color = _o(keys & bit != 0 ? _darkPressed : _dark);

    // Centre square.
    canvas.drawRect(
        Rect.fromCenter(center: rect.center, width: w, height: w), fill(0));

    // Up.
    canvas.drawRRect(
        RRect.fromRectAndCorners(
            Rect.fromLTRB(cx - w / 2, cy - arm, cx + w / 2, cy - w / 2),
            topLeft: r, topRight: r),
        fill(GbaButton.up));
    // Down.
    canvas.drawRRect(
        RRect.fromRectAndCorners(
            Rect.fromLTRB(cx - w / 2, cy + w / 2, cx + w / 2, cy + arm),
            bottomLeft: r, bottomRight: r),
        fill(GbaButton.down));
    // Left.
    canvas.drawRRect(
        RRect.fromRectAndCorners(
            Rect.fromLTRB(cx - arm, cy - w / 2, cx - w / 2, cy + w / 2),
            topLeft: r, bottomLeft: r),
        fill(GbaButton.left));
    // Right.
    canvas.drawRRect(
        RRect.fromRectAndCorners(
            Rect.fromLTRB(cx + w / 2, cy - w / 2, cx + arm, cy + w / 2),
            topRight: r, bottomRight: r),
        fill(GbaButton.right));

    // Direction triangles, pointing outward, centred on each arm.
    final t = w * 0.22; // half-size
    final off = arm * 0.62; // distance from centre
    void triangle(Offset tip, Offset base1, Offset base2) => canvas.drawPath(
        Path()
          ..moveTo(tip.dx, tip.dy)
          ..lineTo(base1.dx, base1.dy)
          ..lineTo(base2.dx, base2.dy)
          ..close(),
        tri);
    triangle(Offset(cx, cy - off - t), Offset(cx - t, cy - off + t), Offset(cx + t, cy - off + t));
    triangle(Offset(cx, cy + off + t), Offset(cx - t, cy + off - t), Offset(cx + t, cy + off - t));
    triangle(Offset(cx - off - t, cy), Offset(cx - off + t, cy - t), Offset(cx - off + t, cy + t));
    triangle(Offset(cx + off + t, cy), Offset(cx + off - t, cy - t), Offset(cx + off - t, cy + t));
  }

  // A (accent) / B (tint) circle with a black label. Pressed → lighten to ~85%.
  void _paintFace(Canvas canvas, Rect rect, String label, Color base, bool down) {
    final fill = down
        ? HSLColor.fromColor(base).withLightness(0.85).toColor()
        : base;
    canvas.drawCircle(
        rect.center, rect.shortestSide / 2, Paint()..color = _o(fill));
    _label(canvas, label, rect.center, rect.shortestSide * 0.42, headingFont,
        FontWeight.w700, Colors.black);
  }

  void _paintPill(Canvas canvas, Rect rect, String label, String family,
      FontWeight weight, Color labelColor, double fontFactor, bool down) {
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(rect.shortestSide / 2)),
        Paint()..color = _o(down ? _darkPressed : _dark));
    _label(canvas, label, rect.center, rect.height * fontFactor, family, weight,
        labelColor);
  }

  // » / ≡: a black circle with a thin grey outline and a grey icon — clearly
  // not an A/B button. Icons are drawn (never depend on font glyphs).
  void _paintSystem(Canvas canvas, ControlId id, Rect rect, bool down) {
    final c = rect.center;
    final s = rect.shortestSide;
    canvas.drawCircle(c, s / 2, Paint()..color = _o(Colors.black));
    canvas.drawCircle(
        c,
        s / 2 - 1,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = _o(down ? accent : _sysOutline));
    final icon = Paint()..color = _o(down ? accent : _sysIcon);
    if (id == ControlId.fastForward) {
      Path chevron(double ox) => Path()
        ..moveTo(c.dx + ox - s * 0.11, c.dy - s * 0.16)
        ..lineTo(c.dx + ox + s * 0.13, c.dy)
        ..lineTo(c.dx + ox - s * 0.11, c.dy + s * 0.16)
        ..close();
      canvas.drawPath(chevron(-s * 0.13), icon);
      canvas.drawPath(chevron(s * 0.11), icon);
    } else {
      final w = s * 0.46, bar = s * 0.08, step = s * 0.16;
      for (final dy in [-step, 0.0, step]) {
        canvas.drawRRect(
            RRect.fromRectAndRadius(
                Rect.fromCenter(center: Offset(c.dx, c.dy + dy), width: w, height: bar),
                Radius.circular(bar / 2)),
            icon);
      }
    }
  }

  void _label(Canvas canvas, String text, Offset center, double fontSize,
      String family, FontWeight weight, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: _o(color),
          fontSize: fontSize,
          fontWeight: weight,
          fontFamily: family,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  void _paintSelection(Canvas canvas, Rect rect) {
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect.inflate(6), const Radius.circular(10)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5
          ..color = accent);
  }

  @override
  bool shouldRepaint(GamepadPainter old) =>
      old.keys != keys ||
      old.pressed != pressed ||
      old.opacity != opacity ||
      old.accent != accent ||
      old.tint != tint ||
      old.gameRect != gameRect ||
      old.selected != selected ||
      !identical(old.layout, layout);
}
