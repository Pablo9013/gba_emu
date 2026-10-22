// "Press a button for X" mapping screen. Lets the user bind every GBA action
// (plus fast-forward and menu) for the default profile or a specific detected
// controller. Works for keyboards too (their keys arrive on the same channel).

import 'package:flutter/material.dart';

import '../input/controller_mappings.dart';
import '../input/controller_profile.dart';
import '../input/gamepad_channel.dart';

class ControllerMappingScreen extends StatefulWidget {
  const ControllerMappingScreen({super.key, required this.mappings});

  final ControllerMappings mappings;

  @override
  State<ControllerMappingScreen> createState() => _ControllerMappingScreenState();
}

class _ControllerMappingScreenState extends State<ControllerMappingScreen> {
  final GamepadChannel _channel = GamepadChannel();
  String _device = ControllerProfile.defaultName;
  final Set<String> _devices = {ControllerProfile.defaultName};
  GbaAction? _capturing;

  @override
  void initState() {
    super.initState();
    _devices.addAll(widget.mappings.knownDevices);
    _channel.events.listen(_onEvent);
    _channel.start();
  }

  void _onEvent(event) {
    var changed = _devices.add(event.device);
    if (_capturing != null && event.pressed) {
      _editingProfile().bind(_capturing!, event.trigger);
      widget.mappings.save();
      _capturing = null;
      changed = true;
    }
    if (changed && mounted) setState(() {});
  }

  ControllerProfile _editingProfile() => _device == ControllerProfile.defaultName
      ? widget.mappings.defaultProfile
      : widget.mappings.ensureProfile(_device);

  void _rebind(GbaAction action) => setState(() => _capturing = action);

  void _clear(GbaAction action) {
    setState(() {
      _editingProfile().unbind(action);
      _capturing = null;
    });
    widget.mappings.save();
  }

  void _resetDefaults() {
    final profile = _editingProfile();
    profile.bindings
      ..clear()
      ..addAll(ControllerProfile.defaults().bindings);
    widget.mappings.save();
    setState(() => _capturing = null);
  }

  @override
  void dispose() {
    _channel.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final profile = _editingProfile();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Controls'),
        actions: [
          TextButton(onPressed: _resetDefaults, child: const Text('Reset')),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                const Text('Profile:'),
                const SizedBox(width: 12),
                Expanded(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: _device,
                    items: [
                      for (final d in _devices)
                        DropdownMenuItem(
                          value: d,
                          child: Text(
                            d == ControllerProfile.defaultName ? 'Default' : d,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (d) => setState(() {
                      _device = d ?? ControllerProfile.defaultName;
                      _capturing = null;
                    }),
                  ),
                ),
              ],
            ),
          ),
          if (_capturing != null)
            MaterialBanner(
              content: Text('Press a button for ${_capturing!.label}…'),
              actions: [
                TextButton(
                  onPressed: () => setState(() => _capturing = null),
                  child: const Text('Cancel'),
                ),
              ],
            ),
          Expanded(
            child: ListView(
              children: [
                for (final action in GbaAction.values)
                  ListTile(
                    title: Text(action.label),
                    subtitle: Text(
                      _capturing == action
                          ? 'Press a button…'
                          : (profile.triggerFor(action)?.label ?? 'Not set'),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          onPressed: () => _rebind(action),
                          child: const Text('Rebind'),
                        ),
                        IconButton(
                          tooltip: 'Clear',
                          icon: const Icon(Icons.clear),
                          onPressed: profile.triggerFor(action) == null
                              ? null
                              : () => _clear(action),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
