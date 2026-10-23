// On-screen GBA gamepad with real multi-touch: each finger is tracked
// separately, so you can hold the D-pad and press A/B at the same time, and
// slide a finger across buttons (or around the D-pad) without lifting it.
//
// Controls, their positions and sizes come from a GamepadLayout (see
// gamepad_layout.dart), so the layout editor can move/resize everything. On top
// of the GBA buttons it also hosts on-screen fast-forward and menu buttons,
// which fire once on the press edge.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../emulator/gba_core.dart';
import 'gamepad_layout.dart';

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
            colors: Theme.of(context).colorScheme,
          ),
        ),
      );
    });
  }
}

/// Paints the controls of a [GamepadLayout]. Shared by play and the editor.
class GamepadPainter extends CustomPainter {
  GamepadPainter({
    required this.layout,
    required this.colors,
    this.keys = 0,
    this.pressed = const {},
    this.opacity = 0.5,
    this.gameRect,
    this.selected,
    this.fontFamily,
  });

  final GamepadLayout layout;
  final ColorScheme colors;
  final int keys;
  final Set<ControlId> pressed;
  final double opacity;
  final Rect? gameRect; // if set, controls over it are drawn dimmer
  final ControlId? selected; // highlighted in the editor
  final String? fontFamily; // used by the golden renderer; null = app default

  /// How much to fade a control that sits over the game image (last-resort
  /// overlap on tight landscape screens) so the game still reads through it.
  static const double _overlapDim = 0.5;

  @override
  void paint(Canvas canvas, Size size) {
    for (final id in ControlId.values) {
      final spec = layout.controls[id];
      if (spec == null) continue;
      final rect = spec.rectIn(size, id.shape);
      final o = (gameRect != null && rect.overlaps(gameRect!))
          ? opacity * _overlapDim
          : opacity;
      final idleAlpha = (o * 0.4).clamp(0.05, 1.0);
      final pressedAlpha = (o + 0.35).clamp(0.2, 1.0);
      final labelAlpha = (o + 0.35).clamp(0.3, 1.0);
      final idle = Paint()..color = colors.onSurface.withValues(alpha: idleAlpha);
      final hot = Paint()..color = colors.primary.withValues(alpha: pressedAlpha);

      if (id == ControlId.dpad) {
        _paintDpad(canvas, rect, idle, o);
      } else if (id == ControlId.fastForward || id == ControlId.menu) {
        // System actions: outlined, icon-only, lower opacity — never read as A/B.
        _paintAction(canvas, id, rect, pressed.contains(id), idleAlpha, labelAlpha);
      } else {
        final paint = pressed.contains(id) ? hot : idle;
        final rr = RRect.fromRectAndRadius(rect, Radius.circular(rect.shortestSide / 2));
        canvas.drawRRect(rr, paint);
        _paintLabel(canvas, id.label, rect, labelAlpha);
      }
      if (id == selected) _paintSelection(canvas, rect);
    }
  }

  void _paintDpad(Canvas canvas, Rect rect, Paint idle, double o) {
    final c = rect.center;
    final arm = rect.width / 2;
    final w = arm * 0.62;
    final radius = Radius.circular(w * 0.2);
    final hot = Paint()..color = colors.primary.withValues(alpha: (o + 0.35).clamp(0.2, 1.0));
    Paint fill(int bit) => keys & bit != 0 ? hot : idle;
    canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromCenter(center: c, width: w, height: w), radius), idle);
    void armRect(int bit, Rect r) =>
        canvas.drawRRect(RRect.fromRectAndRadius(r, radius), fill(bit));
    armRect(GbaButton.up, Rect.fromLTRB(c.dx - w / 2, c.dy - arm, c.dx + w / 2, c.dy - w / 2));
    armRect(GbaButton.down, Rect.fromLTRB(c.dx - w / 2, c.dy + w / 2, c.dx + w / 2, c.dy + arm));
    armRect(GbaButton.left, Rect.fromLTRB(c.dx - arm, c.dy - w / 2, c.dx - w / 2, c.dy + w / 2));
    armRect(GbaButton.right, Rect.fromLTRB(c.dx + w / 2, c.dy - w / 2, c.dx + arm, c.dy + w / 2));
  }

  // Fast-forward / menu: a thin outlined circle with a vector icon (double
  // chevron / hamburger), dimmer than the game buttons so it reads as a
  // secondary system control. Icons are drawn (not glyphs) so they never depend
  // on font coverage.
  void _paintAction(Canvas canvas, ControlId id, Rect rect, bool isPressed,
      double idleAlpha, double labelAlpha) {
    final tint = (isPressed ? colors.primary : colors.onSurface);
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = (rect.shortestSide * 0.06).clamp(1.0, 2.5)
      ..color = tint.withValues(alpha: (idleAlpha + 0.1).clamp(0.1, 1.0));
    canvas.drawCircle(rect.center, rect.shortestSide / 2, ring);

    final iconAlpha = (labelAlpha * 0.9).clamp(0.3, 1.0);
    final fill = Paint()..color = tint.withValues(alpha: iconAlpha);
    final c = rect.center;
    final s = rect.shortestSide;

    if (id == ControlId.fastForward) {
      // Two right-pointing triangles (»).
      Path chevron(double ox) => Path()
        ..moveTo(c.dx + ox - s * 0.11, c.dy - s * 0.16)
        ..lineTo(c.dx + ox + s * 0.13, c.dy)
        ..lineTo(c.dx + ox - s * 0.11, c.dy + s * 0.16)
        ..close();
      canvas.drawPath(chevron(-s * 0.13), fill);
      canvas.drawPath(chevron(s * 0.11), fill);
    } else {
      // Three horizontal bars (hamburger).
      final w = s * 0.46;
      final bar = s * 0.075;
      final step = s * 0.16;
      for (final dy in [-step, 0.0, step]) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset(c.dx, c.dy + dy), width: w, height: bar),
            Radius.circular(bar / 2),
          ),
          fill,
        );
      }
    }
  }

  void _paintLabel(Canvas canvas, String label, Rect rect, double alpha) {
    if (label.isEmpty) return;
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          color: colors.onSurface.withValues(alpha: alpha),
          fontSize: rect.shortestSide * (label.length > 1 ? 0.36 : 0.5),
          fontWeight: FontWeight.w600,
          fontFamily: fontFamily,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, rect.center - Offset(tp.width / 2, tp.height / 2));
  }

  void _paintSelection(Canvas canvas, Rect rect) {
    final border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = colors.primary;
    canvas.drawRect(rect.inflate(6), border);
  }

  @override
  bool shouldRepaint(GamepadPainter old) =>
      old.keys != keys ||
      old.pressed != pressed ||
      old.opacity != opacity ||
      old.gameRect != gameRect ||
      old.selected != selected ||
      !identical(old.layout, layout);
}
