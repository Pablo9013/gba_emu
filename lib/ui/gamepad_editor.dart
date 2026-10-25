// Layout edit mode: fills the same region the gamepad occupies, lets you drag
// a control to move it and resize the selected control, set global opacity, and
// reset to defaults. Commits the edited layout back on Done.

import 'package:flutter/material.dart';

import 'gamepad.dart';
import 'gamepad_layout.dart';
import 'theme.dart';

class GamepadEditor extends StatefulWidget {
  const GamepadEditor({
    super.key,
    required this.layout,
    required this.opacity,
    required this.landscape,
    required this.onCommit,
    required this.onReset,
  });

  final GamepadLayout layout;
  final double opacity;
  final bool landscape;

  /// Called on Done with the edited layout + opacity.
  final void Function(GamepadLayout layout, double opacity) onCommit;

  /// Called on Reset: this orientation goes back to the adaptive auto layout.
  final VoidCallback onReset;

  @override
  State<GamepadEditor> createState() => _GamepadEditorState();
}

class _GamepadEditorState extends State<GamepadEditor> {
  late final Map<ControlId, ControlSpec> _controls = {...widget.layout.controls};
  late double _opacity = widget.opacity;
  ControlId? _selected;
  Size _size = Size.zero;

  GamepadLayout get _working => GamepadLayout(_controls);

  // Smallest control whose (slightly inflated) rect contains the point.
  ControlId? _hit(Offset p) {
    ControlId? best;
    double bestArea = double.infinity;
    for (final id in ControlId.values) {
      final rect = _controls[id]!.rectIn(_size, id.shape).inflate(8);
      if (rect.contains(p)) {
        final area = rect.width * rect.height;
        if (area < bestArea) {
          bestArea = area;
          best = id;
        }
      }
    }
    return best;
  }

  void _moveSelected(Offset delta) {
    final id = _selected;
    if (id == null || _size == Size.zero) return;
    final spec = _controls[id]!;
    setState(() {
      _controls[id] = spec.copyWith(
        cx: (spec.cx + delta.dx / _size.width).clamp(0.0, 1.0),
        cy: (spec.cy + delta.dy / _size.height).clamp(0.0, 1.0),
      );
    });
  }

  void _resizeSelected(double size) {
    final id = _selected;
    if (id == null) return;
    setState(() => _controls[id] = _controls[id]!.copyWith(size: size));
  }

  void _reset() => widget.onReset(); // parent reverts this orientation to auto

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return LayoutBuilder(builder: (context, constraints) {
      _size = constraints.biggest;
      return Stack(children: [
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (e) => setState(() => _selected = _hit(e.localPosition)),
          onPanStart: (e) => setState(() => _selected = _hit(e.localPosition)),
          onPanUpdate: (e) => _moveSelected(e.delta),
          child: CustomPaint(
            size: constraints.biggest,
            painter: GamepadPainter(
              layout: _working,
              accent: c.accent,
              tint: c.tint,
              opacity: _opacity,
              selected: _selected,
            ),
          ),
        ),
        _toolbar(context),
      ]);
    });
  }

  Widget _toolbar(BuildContext context) {
    final selected = _selected;
    return Positioned(
      left: 8,
      right: 8,
      top: 8,
      child: Material(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              Expanded(
                child: Text(
                  selected == null
                      ? 'Drag a control to move it'
                      : 'Editing: ${_name(selected)}',
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
              TextButton(onPressed: _reset, child: const Text('Reset')),
              FilledButton(
                onPressed: () => widget.onCommit(_working, _opacity),
                child: const Text('Done'),
              ),
            ]),
            Row(children: [
              const Icon(Icons.photo_size_select_small, color: Colors.white70, size: 18),
              Expanded(
                child: Slider(
                  value: selected == null
                      ? 0.2
                      : _controls[selected]!.size.clamp(0.05, 0.6),
                  min: 0.05,
                  max: 0.6,
                  onChanged: selected == null ? null : _resizeSelected,
                ),
              ),
              const Icon(Icons.opacity, color: Colors.white70, size: 18),
              Expanded(
                child: Slider(
                  value: _opacity.clamp(0.1, 1.0),
                  min: 0.1,
                  max: 1.0,
                  onChanged: (v) => setState(() => _opacity = v),
                ),
              ),
            ]),
          ]),
        ),
      ),
    );
  }

  String _name(ControlId id) => switch (id) {
        ControlId.dpad => 'D-pad',
        ControlId.fastForward => 'Fast-forward',
        ControlId.menu => 'Menu',
        _ => id.label,
      };
}
