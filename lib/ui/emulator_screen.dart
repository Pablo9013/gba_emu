// Runs one game. The emulation + audio run on a native thread inside the
// bridge (see native/gba_bridge.c); this screen is display-only: a Ticker pulls
// the newest finished frame once per vsync, renders it, and polls the bridge
// for state-save/load results. Input and commands go straight to the thread.

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../emulator/game_library.dart';
import '../emulator/gba_core.dart';
import '../emulator/save_states.dart';
import 'gamepad.dart';
import 'state_slots_sheet.dart';

class EmulatorScreen extends StatefulWidget {
  const EmulatorScreen({super.key, required this.game, this.resume = false});

  final GameFiles game;

  /// Load the auto-save slot right after starting (library "Resume").
  final bool resume;

  @override
  State<EmulatorScreen> createState() => _EmulatorScreenState();
}

/// Fast-forward speeds: 2x/3x/4x throttled, plus unthrottled "max".
enum _FfSpeed {
  x2(2.0, '2×'),
  x3(3.0, '3×'),
  x4(4.0, '4×'),
  max(0.0, 'MAX');

  const _FfSpeed(this.multiplier, this.label);
  final double multiplier;
  final String label;
  bool get isMax => this == _FfSpeed.max;
}

class _EmulatorScreenState extends State<EmulatorScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final GbaCore _core;
  late final Ticker _ticker;
  ui.Image? _image;
  int _lastSeq = -1;
  bool _decoding = false;
  bool _paused = false;
  String? _error;

  // Fast-forward: a selected speed, plus toggle and hold states (either engages).
  _FfSpeed _ffSpeed = _FfSpeed.x3;
  bool _ffToggle = false;
  bool _ffHold = false;
  bool get _ffOn => _ffToggle || _ffHold;

  // Pending state commands, by request id: (success message, failure message).
  int _nextRequestId = 1;
  final Map<int, (String, String)> _pending = {};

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
    if (widget.resume && game.states.hasAutoSave()) {
      _core.request(GbaCmd.loadState,
          path: game.states.stateFile(SaveStateManager.autoSlot).path,
          id: _nextRequestId++); // result ignored: resuming silently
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
      final msgs = _pending.remove(e.id);
      if (msgs != null) _toast(e.ok ? msgs.$1 : msgs.$2);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Pause emulation + audio in the background and auto-save, in case the OS
    // kills us while backgrounded. Battery data is already safe.
    final active = state == AppLifecycleState.resumed;
    if (active == !_paused) return;
    _paused = !active;
    if (_error != null) return;
    if (_paused) {
      _autoSave(); // queued; the emulation thread flushes it before idling
      _core.pause();
    } else {
      _core.resume();
    }
  }

  // --- save states ----------------------------------------------------------

  /// Encodes the current frame to a PNG thumbnail beside the state file.
  Future<void> _writeThumbnail(File dest) async {
    final img = _image;
    if (img == null) return;
    try {
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      if (data != null) {
        await dest.writeAsBytes(data.buffer.asUint8List(), flush: true);
      }
    } catch (_) {
      // Best-effort: a missing thumbnail just shows a placeholder.
    }
  }

  void _saveState(int slot) {
    final states = widget.game.states;
    final id = _nextRequestId++;
    final where = slot == SaveStateManager.autoSlot ? 'auto slot' : 'slot $slot';
    _pending[id] = ('Saved to $where', 'Could not save to $where');
    _core.request(GbaCmd.saveState, path: states.stateFile(slot).path, id: id);
    _writeThumbnail(states.thumbnailFile(slot)); // fire-and-forget
  }

  void _loadState(int slot) {
    final states = widget.game.states;
    final id = _nextRequestId++;
    final where = slot == SaveStateManager.autoSlot ? 'auto slot' : 'slot $slot';
    _pending[id] = ('Loaded $where', 'Could not load $where');
    _core.request(GbaCmd.loadState, path: states.stateFile(slot).path, id: id);
  }

  /// Auto-save to the auto slot (no toast). [awaitThumbnail] when leaving, so
  /// the PNG is written while the frame image is still alive.
  Future<void> _autoSave({bool awaitThumbnail = false}) async {
    if (_error != null) return;
    final states = widget.game.states;
    _core.request(GbaCmd.saveState,
        path: states.stateFile(SaveStateManager.autoSlot).path,
        id: _nextRequestId++);
    final thumb = _writeThumbnail(states.thumbnailFile(SaveStateManager.autoSlot));
    if (awaitThumbnail) await thumb;
  }

  Future<void> _leave() async {
    if (_error == null) await _autoSave(awaitThumbnail: true);
    if (mounted) Navigator.of(context).pop();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 1)));
  }

  // --- fast-forward ---------------------------------------------------------

  void _applyFastForward() {
    if (_ffOn) {
      if (_ffSpeed.isMax) {
        _core.setUnthrottled(true);
      } else {
        _core.setUnthrottled(false);
        _core.setSpeed(_ffSpeed.multiplier);
      }
    } else {
      _core.setUnthrottled(false);
      _core.setSpeed(1.0);
    }
    setState(() {});
  }

  void _toggleFastForward() {
    _ffToggle = !_ffToggle;
    _applyFastForward();
  }

  void _setHoldFastForward(bool held) {
    if (_ffHold == held) return;
    _ffHold = held;
    _applyFastForward();
  }

  void _chooseSpeed(_FfSpeed speed) {
    _ffSpeed = speed;
    if (_ffOn) {
      _applyFastForward();
    } else {
      setState(() {});
    }
  }

  Future<void> _openStates() async {
    _core.pause();
    await showStateSlots(
      context,
      states: widget.game.states,
      title: _core.title.isEmpty ? widget.game.name : _core.title,
      onSave: _saveState,
      onLoad: _loadState,
    );
    if (mounted) _core.resume();
  }

  Future<void> _openMenu() async {
    _core.pause();
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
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
    _core.dispose(); // stops the thread, drains the queue, flushes the save
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Scaffold(appBar: AppBar(), body: Center(child: Text(_error!)));
    }
    final colors = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(children: [
            Row(children: [
              IconButton(
                color: Colors.white70,
                icon: const Icon(Icons.arrow_back),
                onPressed: _leave,
              ),
              const Spacer(),
              // Fast-forward speed chooser.
              PopupMenuButton<_FfSpeed>(
                tooltip: 'Fast-forward speed',
                initialValue: _ffSpeed,
                onSelected: _chooseSpeed,
                itemBuilder: (_) => [
                  for (final s in _FfSpeed.values)
                    PopupMenuItem(value: s, child: Text(s.label)),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(_ffSpeed.label,
                      style: TextStyle(
                          color: colors.primary, fontWeight: FontWeight.w700)),
                ),
              ),
              // Hold-to-fast-forward.
              GestureDetector(
                onTapDown: (_) => _setHoldFastForward(true),
                onTapUp: (_) => _setHoldFastForward(false),
                onTapCancel: () => _setHoldFastForward(false),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Icon(Icons.keyboard_double_arrow_right,
                      color: _ffHold ? colors.primary : Colors.white70),
                ),
              ),
              // Toggle fast-forward.
              IconButton(
                color: _ffToggle ? colors.primary : Colors.white70,
                tooltip: 'Toggle fast-forward',
                icon: const Icon(Icons.fast_forward),
                onPressed: _toggleFastForward,
              ),
              IconButton(
                color: Colors.white70,
                tooltip: 'Save states',
                icon: const Icon(Icons.bookmarks_outlined),
                onPressed: _openStates,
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
      ),
    );
  }
}
