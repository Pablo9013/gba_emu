// Controller mapping model: which physical input triggers each GBA action.
//
// All of this is pure Dart (no Flutter, no platform calls) so it can be
// unit-tested. Physical inputs are described in raw Android terms — a key code,
// or a motion axis + sign — because that is what the Android input channel
// reports (see lib/input/gamepad_channel.dart) and what the mapping screen
// captures. Profiles persist as JSON (see controller_mappings.dart).

import '../emulator/gba_core.dart';

/// Everything a controller can be bound to: the 10 GBA buttons plus the two
/// app actions (fast-forward, menu).
enum GbaAction {
  up,
  down,
  left,
  right,
  a,
  b,
  l,
  r,
  start,
  select,
  fastForward,
  menu;

  /// The GBA key bit this action feeds, or null for app actions (FF, menu).
  int? get gbaBit => switch (this) {
        GbaAction.up => GbaButton.up,
        GbaAction.down => GbaButton.down,
        GbaAction.left => GbaButton.left,
        GbaAction.right => GbaButton.right,
        GbaAction.a => GbaButton.a,
        GbaAction.b => GbaButton.b,
        GbaAction.l => GbaButton.l,
        GbaAction.r => GbaButton.r,
        GbaAction.start => GbaButton.start,
        GbaAction.select => GbaButton.select,
        GbaAction.fastForward => null,
        GbaAction.menu => null,
      };

  String get label => switch (this) {
        GbaAction.up => 'Up',
        GbaAction.down => 'Down',
        GbaAction.left => 'Left',
        GbaAction.right => 'Right',
        GbaAction.a => 'A',
        GbaAction.b => 'B',
        GbaAction.l => 'L',
        GbaAction.r => 'R',
        GbaAction.start => 'Start',
        GbaAction.select => 'Select',
        GbaAction.fastForward => 'Fast-forward',
        GbaAction.menu => 'Menu',
      };
}

/// A physical input that can be bound to an action: either a key press or a
/// motion axis pushed in one direction.
sealed class InputTrigger {
  const InputTrigger();

  factory InputTrigger.fromJson(Map<String, dynamic> json) {
    return switch (json['t']) {
      'k' => KeyTrigger(json['code'] as int),
      'a' => AxisTrigger(json['axis'] as int, json['sign'] as int),
      _ => throw FormatException('unknown trigger: $json'),
    };
  }

  Map<String, dynamic> toJson();

  /// Short human-readable description for the mapping screen.
  String get label;
}

/// A key press, identified by its Android key code (e.g. BUTTON_A = 96).
class KeyTrigger extends InputTrigger {
  const KeyTrigger(this.code);
  final int code;

  @override
  Map<String, dynamic> toJson() => {'t': 'k', 'code': code};

  @override
  String get label => 'Key $code';

  @override
  bool operator ==(Object other) => other is KeyTrigger && other.code == code;
  @override
  int get hashCode => Object.hash('k', code);
}

/// A motion axis pushed in one direction: [sign] is -1 or +1. Covers hat
/// D-pads (AXIS_HAT_X/Y) and analog sticks (AXIS_X/Y, ...).
class AxisTrigger extends InputTrigger {
  const AxisTrigger(this.axis, this.sign);
  final int axis;
  final int sign; // -1 or +1

  @override
  Map<String, dynamic> toJson() => {'t': 'a', 'axis': axis, 'sign': sign};

  @override
  String get label => 'Axis $axis${sign < 0 ? '-' : '+'}';

  @override
  bool operator ==(Object other) =>
      other is AxisTrigger && other.axis == axis && other.sign == sign;
  @override
  int get hashCode => Object.hash('a', axis, sign);
}

/// The binding set for one controller (identified by its device name), or the
/// shared "default" profile used when a device has no profile of its own.
class ControllerProfile {
  ControllerProfile({required this.device, Map<GbaAction, InputTrigger>? bindings})
      : bindings = bindings ?? {};

  /// Device name, or [defaultName] for the fallback profile.
  final String device;
  final Map<GbaAction, InputTrigger> bindings;

  static const String defaultName = 'default';

  InputTrigger? triggerFor(GbaAction action) => bindings[action];

  /// The action currently bound to [trigger], if any (for reverse lookup).
  GbaAction? actionFor(InputTrigger trigger) {
    for (final entry in bindings.entries) {
      if (entry.value == trigger) return entry.key;
    }
    return null;
  }

  void bind(GbaAction action, InputTrigger trigger) {
    // A physical input drives at most one action: clear any previous owner.
    bindings.removeWhere((_, t) => t == trigger);
    bindings[action] = trigger;
  }

  void unbind(GbaAction action) => bindings.remove(action);

  Map<String, dynamic> toJson() => {
        'device': device,
        'bindings': {
          for (final e in bindings.entries) e.key.name: e.value.toJson(),
        },
      };

  factory ControllerProfile.fromJson(Map<String, dynamic> json) {
    final raw = (json['bindings'] as Map).cast<String, dynamic>();
    final bindings = <GbaAction, InputTrigger>{};
    for (final entry in raw.entries) {
      final action = GbaAction.values.asNameMap()[entry.key];
      if (action != null) {
        bindings[action] =
            InputTrigger.fromJson((entry.value as Map).cast<String, dynamic>());
      }
    }
    return ControllerProfile(device: json['device'] as String, bindings: bindings);
  }

  /// A sensible default for a typical Android gamepad. D-pad and face buttons
  /// use standard Android key codes; users can rebind anything in the mapping
  /// screen (including for keyboards, whose codes differ).
  factory ControllerProfile.defaults({String device = defaultName}) {
    return ControllerProfile(device: device, bindings: {
      GbaAction.up: const KeyTrigger(19), // DPAD_UP
      GbaAction.down: const KeyTrigger(20), // DPAD_DOWN
      GbaAction.left: const KeyTrigger(21), // DPAD_LEFT
      GbaAction.right: const KeyTrigger(22), // DPAD_RIGHT
      GbaAction.a: const KeyTrigger(96), // BUTTON_A
      GbaAction.b: const KeyTrigger(97), // BUTTON_B
      GbaAction.l: const KeyTrigger(102), // BUTTON_L1
      GbaAction.r: const KeyTrigger(103), // BUTTON_R1
      GbaAction.start: const KeyTrigger(108), // BUTTON_START
      GbaAction.select: const KeyTrigger(109), // BUTTON_SELECT
      GbaAction.fastForward: const KeyTrigger(99), // BUTTON_X
      GbaAction.menu: const KeyTrigger(100), // BUTTON_Y
    });
  }
}
