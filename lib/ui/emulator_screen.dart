// Runs one game: frame pacing, rendering, touch input, save states.
//
// v0.1 runs the core on the UI isolate, which mGBA is fast enough for.
// Moving emulation to its own native thread, together with audio, is planned
// for v0.5.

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
  static const _frameTime = Duration(microseconds: 1000000 ~/ GbaCore.framesPerSecond);
  static const _maxCatchUpFrames = 3; // after a hitch, skip ahead instead of spiralling

  late final GbaCore _core;
  late final Ticker _ticker;
  Duration _lastTick = Duration.zero;
  Duration _behind = Duration.zero;
  ui.Image? _image;
  bool _decoding = false;
  bool _paused = false;
  bool _fastForward = false;
  String? _error;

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
    _core.reset();
    _ticker.start();
  }

  void _onTick(Duration elapsed) {
    if (_paused) {
      _lastTick = elapsed;
      return;
    }
    _behind += elapsed - _lastTick;
    _lastTick = elapsed;

    var frames = 0;
    final limit = _fastForward ? _maxCatchUpFrames * 3 : _maxCatchUpFrames;
    while (_behind >= _frameTime && frames < limit) {
      _core.runFrame();
      _behind -= _frameTime;
      frames++;
    }
    if (_fastForward) {
      // Fast-forward: run the extra frames now, drop the debt.
      for (; frames < limit; frames++) {
        _core.runFrame();
      }
      _behind = Duration.zero;
    } else if (_behind > _frameTime * _maxCatchUpFrames) {
      _behind = Duration.zero; // we fell far behind (app paused, GC…): resync
    }
    if (frames > 0) _present();
  }

  void _present() {
    if (_decoding) return; // previous frame still decoding; show the next one
    _decoding = true;
    // Copy: the native buffer changes on the next runFrame().
    final pixels = Uint8List.fromList(_core.pixels);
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

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Stop emulating in the background; battery data is already on disk.
    final active = state == AppLifecycleState.resumed;
    if (active == !_paused) return;
    setState(() => _paused = !active);
  }

  Future<void> _saveState(int slot) async {
    final ok = _core.saveState(widget.game.stateSlot(slot).path);
    _toast(ok ? 'Saved to slot $slot' : 'Could not save state');
  }

  Future<void> _loadState(int slot) async {
    final file = widget.game.stateSlot(slot);
    if (!await file.exists()) {
      _toast('Slot $slot is empty');
      return;
    }
    final ok = _core.loadState(file.path);
    _toast(ok ? 'Loaded slot $slot' : 'Could not load state');
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 1)));
  }

  Future<void> _openMenu() async {
    setState(() => _paused = true);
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
              _core.reset();
            },
          ),
        ]),
      ),
    );
    if (mounted) setState(() => _paused = false);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _core.dispose(); // closes the battery save file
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
              onPressed: () => setState(() => _fastForward = !_fastForward),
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
