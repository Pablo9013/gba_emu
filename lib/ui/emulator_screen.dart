// Runs one game. The emulation + audio run on a native thread inside the
// bridge (see native/gba_bridge.c); this screen is display-only: a Ticker pulls
// the newest finished frame once per vsync, renders it, and polls the bridge
// for state-save/load results. Input and commands go straight to the thread.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../emulator/game_library.dart';
import '../emulator/gba_core.dart';
import 'gamepad.dart';

class EmulatorScreen extends StatefulWidget {
  const EmulatorScreen({super.key, required this.game});

  final GameFiles game;

  @override
  State<EmulatorScreen> createState() => _EmulatorScreenState();
}

class _EmulatorScreenState extends State<EmulatorScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const _fastForwardSpeed = 3.0;

  late final GbaCore _core;
  late final Ticker _ticker;
  ui.Image? _image;
  int _lastSeq = -1;
  bool _decoding = false;
  bool _paused = false;
  bool _fastForward = false;
  String? _error;

  // Pending state commands, by request id, so we can toast their results.
  int _nextRequestId = 1;
  final Map<int, String> _pending = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _core = GbaCore();
    _ticker = createTicker(_onTick);
    _start();
  }

  void _start() {
    final game = widget.game;
    if (!_core.loadRom(game.rom.path)) {
      _error = 'Could not load ${game.name}. Is it a valid .gba file?';
      return;
    }
    if (!_core.loadSave(game.save.path)) {
      _error = 'Could not open the save file for ${game.name}.';
      return;
    }
    if (!_core.start()) {
      _error = 'Could not start ${game.name}.';
      return;
    }
    _ticker.start();
  }

  // Display loop: grab the newest frame (if it changed) and drain events.
  void _onTick(Duration _) {
    _drainEvents();
    if (_decoding) return; // a previous frame is still decoding
    final frame = _core.nextFrame(_lastSeq);
    if (frame == null) return;
    _lastSeq = frame.seq;
    _present(frame.pixels);
  }

  void _present(Uint8List pixels) {
    _decoding = true;
    ui.decodeImageFromPixels(
      pixels,
      GbaCore.screenWidth,
      GbaCore.screenHeight,
      ui.PixelFormat.rgba8888,
      (image) {
        _decoding = false;
        if (!mounted) {
          image.dispose();
          return;
        }
        final old = _image;
        setState(() => _image = image);
        old?.dispose();
      },
    );
  }

  void _drainEvents() {
    for (GbaEvent? e = _core.pollEvent(); e != null; e = _core.pollEvent()) {
      final label = _pending.remove(e.id);
      if (label != null) _toast(e.ok ? label : 'Could not $label'.toLowerCase());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Pause emulation + audio in the background; battery data is already safe.
    final active = state == AppLifecycleState.resumed;
    if (active == !_paused) return;
    _paused = !active;
    if (_error != null) return;
    if (_paused) {
      _core.pause();
    } else {
      _core.resume();
    }
  }

  void _saveState(int slot) {
    final id = _nextRequestId++;
    _pending[id] = 'Saved to slot $slot';
    _core.request(GbaCmd.saveState, path: widget.game.stateSlot(slot).path, id: id);
  }

  Future<void> _loadState(int slot) async {
    final file = widget.game.stateSlot(slot);
    if (!await file.exists()) {
      _toast('Slot $slot is empty');
      return;
    }
    final id = _nextRequestId++;
    _pending[id] = 'Loaded slot $slot';
    _core.request(GbaCmd.loadState, path: file.path, id: id);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 1)));
  }

  void _toggleFastForward() {
    setState(() => _fastForward = !_fastForward);
    _core.setSpeed(_fastForward ? _fastForwardSpeed : 1.0);
  }

  Future<void> _openMenu() async {
    _core.pause();
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(_core.title.isEmpty ? widget.game.name : _core.title)),
          for (final slot in [1, 2, 3])
            ListTile(
              leading: const Icon(Icons.save_outlined),
              title: Text('Slot $slot'),
              trailing: Wrap(spacing: 8, children: [
                TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                    _saveState(slot);
                  },
                  child: const Text('Save'),
                ),
                TextButton(
                  onPressed: () {
                    Navigator.pop(context);
                    _loadState(slot);
                  },
                  child: const Text('Load'),
                ),
              ]),
            ),
          ListTile(
            leading: const Icon(Icons.restart_alt),
            title: const Text('Reset game'),
            onTap: () {
              Navigator.pop(context);
              _core.request(GbaCmd.reset, id: _nextRequestId++);
            },
          ),
        ]),
      ),
    );
    if (mounted) _core.resume();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _core.dispose(); // stops the thread and flushes the battery save
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Scaffold(appBar: AppBar(), body: Center(child: Text(_error!)));
    }
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(children: [
          Row(children: [
            IconButton(
              color: Colors.white70,
              icon: const Icon(Icons.arrow_back),
              onPressed: () => Navigator.pop(context),
            ),
            const Spacer(),
            IconButton(
              color: _fastForward ? Theme.of(context).colorScheme.primary : Colors.white70,
              tooltip: 'Fast-forward',
              icon: const Icon(Icons.fast_forward),
              onPressed: _toggleFastForward,
            ),
            IconButton(
              color: Colors.white70,
              tooltip: 'Menu',
              icon: const Icon(Icons.more_vert),
              onPressed: _openMenu,
            ),
          ]),
          AspectRatio(
            aspectRatio: GbaCore.screenWidth / GbaCore.screenHeight,
            child: _image == null
                ? const ColoredBox(color: Colors.black)
                // Nearest-neighbour scaling keeps pixel art sharp.
                : RawImage(image: _image, fit: BoxFit.contain, filterQuality: FilterQuality.none),
          ),
          Expanded(
            // Inherits the app's orange-on-black theme so pressed buttons glow orange.
            child: GbaGamepad(onKeysChanged: _core.setKeys),
          ),
        ]),
      ),
    );
  }
}
