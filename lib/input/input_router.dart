// Translates raw physical input events into GBA key changes and app actions,
// using the active controller profile. Pure Dart (no Flutter) and unit-tested.

import 'controller_mappings.dart';
import 'controller_profile.dart';

typedef VoidCb = void Function();

/// One normalised physical input transition from a device. Axis motion is
/// already reduced to a pressed/released [trigger] by the channel layer.
class RawInputEvent {
  const RawInputEvent({
    required this.device,
    required this.trigger,
    required this.pressed,
  });

  final String device;
  final InputTrigger trigger;
  final bool pressed;
}

class InputRouter {
  InputRouter(
    this._mappings, {
    this.onKeys,
    this.onFastForward,
    this.onMenu,
  });

  final ControllerMappings _mappings;
  final void Function(int mask)? onKeys;
  final void Function(bool held)? onFastForward; // hold-to-fast-forward
  final VoidCb? onMenu;

  final Set<GbaAction> _pressed = {};

  /// Current OR of held GBA button bits.
  int get mask {
    var m = 0;
    for (final action in _pressed) {
      final bit = action.gbaBit;
      if (bit != null) m |= bit;
    }
    return m;
  }

  /// Feeds one event. Returns the action it resolved to, or null if unmapped.
  GbaAction? handle(RawInputEvent event) {
    final action = _mappings.profileFor(event.device).actionFor(event.trigger);
    if (action == null) return null;

    final was = _pressed.contains(action);
    if (event.pressed) {
      _pressed.add(action);
    } else {
      _pressed.remove(action);
    }

    switch (action) {
      case GbaAction.fastForward:
        if (event.pressed != was) onFastForward?.call(event.pressed);
      case GbaAction.menu:
        if (event.pressed && !was) onMenu?.call(); // fire on press edge
      default:
        if (event.pressed != was) onKeys?.call(mask);
    }
    return action;
  }

  /// Clears all held state (e.g. when a controller disconnects or on pause).
  void reset() {
    final hadKeys = mask != 0;
    final wasFf = _pressed.contains(GbaAction.fastForward);
    _pressed.clear();
    if (hadKeys) onKeys?.call(0);
    if (wasFf) onFastForward?.call(false);
  }
}
