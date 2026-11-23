// Runs one game. The emulation + audio run on a native thread inside the
// bridge (see native/gba_bridge.c); this screen is display-only: a Ticker pulls
// the newest finished frame once per vsync, renders it, and polls the bridge
// for state-save/load results. Input and commands go straight to the thread.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../emulator/cheats.dart';
import '../emulator/game_library.dart';
import '../emulator/gba_core.dart';
import '../emulator/save_states.dart';
import '../input/cartridge_sensors.dart';
import '../input/controller_mappings.dart';
import '../input/gamepad_channel.dart';
import '../input/input_router.dart';
import 'cheats_screen.dart';
import 'gamepad.dart';
import 'gamepad_editor.dart';
import 'gamepad_layout.dart';
import 'perf_overlay.dart';
import 'state_slots_sheet.dart';
import 'video.dart';

class EmulatorScreen extends StatefulWidget {
  const EmulatorScreen({
    super.key,
    required this.game,
    this.resume = false,
    this.coreFactory = GbaCore.new,
    this.hardware,
  });

  final GameFiles game;

  /// Load the auto-save slot right after starting (library "Resume").
  final bool resume;

  /// Builds the emulation core. Defaults to the real native-backed [GbaCore];
  /// tests inject a fake so the screen can run without `libgbabridge`.
  final EmuCore Function() coreFactory;

  /// The game's cartridge hardware. Defaults to looking it up from the game code
  /// via the native override DB; tests pass it in (that lookup needs the bridge).
  final CartridgeHardware? hardware;

  @override
  State<EmulatorScreen> createState() => _EmulatorScreenState();
}

/// Fast-forward speeds: 2x/3x/4x throttled, plus unthrottled "max".
enum FfSpeed {
  x2(2.0, '2×'),
  x3(3.0, '3×'),
  x4(4.0, '4×'),
  max(0.0, 'MAX');

  const FfSpeed(this.multiplier, this.label);
  final double multiplier;
  final String label;
  bool get isMax => this == FfSpeed.max;
}

class _EmulatorScreenState extends State<EmulatorScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final EmuCore _core;
  late final Ticker _ticker;
  ui.Image? _image;
  VideoShaders? _videoShaders; // null until the fragment programs finish loading
  int _lastSeq = -1;
  bool _decoding = false;
  bool _paused = false;
  String? _error;

  // Fast-forward: a selected speed, a top-bar toggle, and a controller hold
  // (hold-to-fast-forward lives on physical controllers — on touch both thumbs
  // are already on the gamepad).
  FfSpeed _ffSpeed = FfSpeed.x3;
  bool _ffToggle = false;
  bool _ffControllerHold = false;
  bool get _ffOn => _ffToggle || _ffControllerHold;

  // Physical controllers / keyboard. Touch and controller key masks are OR'd.
  final GamepadChannel _gamepad = GamepadChannel();
  InputRouter? _router;
  StreamSubscription<RawInputEvent>? _inputSub;
  int _touchKeys = 0;
  int _controllerKeys = 0;
  bool _controllerActive = false; // hides the on-screen pad while true
  bool _menuOpen = false;
  bool _leaving = false; // leaving the game: don't re-assert immersive bars

  // On-screen gamepad layout (portrait + landscape), opacity, haptics.
  final LayoutRepository _layoutRepo = LayoutRepository(FileLayoutStore());
  LayoutSettings? _layout;
  bool _editing = false;

  // Per-game cheats; the active codes are pushed to the core once loaded and
  // again whenever the list changes.
  late final CheatRepository _cheatRepo =
      CheatRepository(FileCheatStore(widget.game.id));
  CheatList? _cheats;

  // Cartridge hardware (M3): detected from the game's 4-char code, then driven
  // by the phone's sensors / vibration via [CartridgeSensors].
  late final CartridgeHardware _hardware =
      widget.hardware ?? GbaCore.hardwareForCode(widget.game.gameCode);
  late final CartridgeSensors _sensors = CartridgeSensors(_core, _hardware);
  int _solarLevel = 8; // manual solar brightness 0..10 (shown for solar games)

  // Pending state commands, by request id: (success message, failure message).
  int _nextRequestId = 1;
  final Map<int, (String, String)> _pending = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _core = widget.coreFactory();
    _ticker = createTicker(_onTick);
    _start();
    _initInput();
    _layoutRepo.load().then((l) {
      if (!mounted) return;
      setState(() {
        _layout = l;
        _ffSpeed = FfSpeed.values[l.ffSpeedIndex.clamp(0, FfSpeed.values.length - 1)];
      });
      _applySystemUi();
      _sensors.start(
        rumbleEnabled: l.rumble,
        orientation: MediaQuery.maybeOf(context)?.orientation ?? Orientation.portrait,
        tiltSensitivity: l.tiltSensitivity,
        gyroSensitivity: l.gyroSensitivity,
      );
    });
    _cheatRepo.load().then((c) {
      if (!mounted) return;
      _cheats = c;
      _applyCheats(); // push the saved enabled codes to the running core
    });
    // Load the filter shaders (cached across games); until ready, filters that
    // need a shader fall back to a sharp draw.
    _videoShaders = VideoShaders.instance;
    VideoShaders.load().then((s) {
      if (mounted) setState(() => _videoShaders = s);
    });
    _applySystemUi();
  }

  /// Immersive (bars hidden) while a game is open, if the setting allows.
  void _applySystemUi() {
    final hide = _layout?.hideSystemBars ?? true;
    SystemChrome.setEnabledSystemUIMode(
        hide ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
  }

  @override
  void didChangeMetrics() {
    // Android can restore the bars on rotation/fold — re-assert immersive.
    // But NOT while leaving: we deliberately restored edge-to-edge in _leave,
    // and re-hiding here (during the auto-save await, before the pop) is what
    // left the library with a 0 top inset and content under the status bar.
    if (_leaving) return;
    _applySystemUi();
  }

  Future<void> _initInput() async {
    final mappings = ControllerMappings(FileMappingStore());
    await mappings.load();
    if (!mounted) return;
    _router = InputRouter(
      mappings,
      onKeys: (mask) {
        _controllerKeys = mask;
        _pushKeys();
      },
      onFastForward: (held) {
        _ffControllerHold = held;
        _applyFastForward();
      },
      onMenu: () {
        if (!_menuOpen) _openMenu();
      },
    );
    _inputSub = _gamepad.events.listen((event) {
      if (_router?.handle(event) != null && !_controllerActive) {
        setState(() => _controllerActive = true); // a controller is in use
      }
    });
    _gamepad.start();
  }

  void _pushKeys() {
    if (_error != null) return;
    _core.setKeys(_touchKeys | _controllerKeys);
  }

  void _onTouchKeys(int mask) {
    _touchKeys = mask;
    _pushKeys();
  }

  void _start() {
    final game = widget.game;
    // Per-game state dir (gba/states/<id>/) must exist before the core writes
    // the auto slot or we load one on Resume.
    game.states.stateDir.createSync(recursive: true);
    if (!_core.loadRom(game.rom.path)) {
      _error = 'Could not load ${game.name}. Is it a valid .gba file?';
      return;
    }
    if (!_core.loadSave(game.save.path)) {
      _error = 'Could not open the save file for ${game.name}.';
      return;
    }
    // Use the user-provided official BIOS if one is installed; otherwise mGBA's
    // built-in HLE BIOS is used.
    if (game.bios.existsSync()) _core.loadBios(game.bios.path);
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
    _sensors.pollRumble(); // drive the vibration motor from cartridge rumble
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
    if (active) _applySystemUi(); // Android restores bars across background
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
    _leaving = true; // stop didChangeMetrics from re-hiding the bars
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge); // restore bars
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

  void _chooseSpeed(FfSpeed speed) {
    _ffSpeed = speed;
    final settings = _layout;
    if (settings != null) {
      settings.ffSpeedIndex = speed.index;
      _layoutRepo.save(settings); // persist so Settings + next game agree
    }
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

  // --- cheats ---------------------------------------------------------------

  /// Pushes the currently enabled codes to the core (replacing any previous).
  void _applyCheats() {
    if (_error != null) return;
    final cheats = _cheats;
    if (cheats == null) return;
    _core.setCheats(cheats.toPayload(), id: _nextRequestId++);
  }

  Future<void> _openCheats() async {
    final cheats = _cheats;
    if (cheats == null) return; // still loading
    _core.pause();
    await showCheats(
      context,
      list: cheats,
      title: 'Cheats — ${_core.title.isEmpty ? widget.game.name : _core.title}',
      onChanged: (updated) {
        _cheats = updated;
        _cheatRepo.save(updated); // persist per-game
        _applyCheats(); // live-update the running core
      },
    );
    if (mounted) _core.resume();
  }

  // A motion-sensitivity slider for the in-game menu (0.25x..3x, 1x = base).
  Widget _sensitivitySlider({
    required IconData icon,
    required String label,
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 20, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(icon),
            const SizedBox(width: 12),
            Text('$label  (${value.toStringAsFixed(2)}×)'),
          ]),
          Slider(
            value: value.clamp(0.25, 3.0),
            min: 0.25,
            max: 3.0,
            divisions: 11,
            label: '${value.toStringAsFixed(2)}×',
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Future<void> _openMenu() async {
    _menuOpen = true;
    _core.pause();
    await showModalBottomSheet<void>(
      context: context,
      // Scroll-controlled so the sheet sizes to its content (all items visible
      // in portrait) and scrolls instead of clipping when the list is taller
      // than the screen (e.g. landscape). A plain Column clipped the last items.
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              leading: const Icon(Icons.bookmarks_outlined),
              title: const Text('Save states'),
              onTap: () {
                Navigator.pop(context);
                _openStates();
              },
            ),
            ListTile(
              leading: const Icon(Icons.videogame_asset_outlined),
              title: const Text('Cheats'),
              enabled: _cheats != null,
              onTap: () {
                Navigator.pop(context);
                _openCheats();
              },
            ),
            ListTile(
              leading: const Icon(Icons.fast_forward),
              title: const Text('Fast-forward speed'),
              trailing: Wrap(spacing: 4, children: [
                for (final s in FfSpeed.values)
                  ChoiceChip(
                    label: Text(s.label),
                    selected: _ffSpeed == s,
                    onSelected: (_) {
                      _chooseSpeed(s);
                      setSheet(() {});
                    },
                  ),
              ]),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Edit button layout'),
              onTap: () {
                Navigator.pop(context);
                _enterEditMode();
              },
            ),
            if (_layout != null) ...[
              SwitchListTile(
                secondary: const Icon(Icons.vibration),
                title: const Text('Haptics'),
                value: _layout!.haptics,
                onChanged: (v) {
                  setState(() => _layout!.haptics = v);
                  _layoutRepo.save(_layout!);
                  setSheet(() {});
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.fullscreen),
                title: const Text('Hide system bars'),
                value: _layout!.hideSystemBars,
                onChanged: (v) {
                  setState(() => _layout!.hideSystemBars = v);
                  _layoutRepo.save(_layout!);
                  _applySystemUi();
                  setSheet(() {});
                },
              ),
            ],
            // Motion control (tilt/gyro): a neutral-pose reset.
            if (_hardware.hasMotion)
              ListTile(
                leading: const Icon(Icons.explore_outlined),
                title: const Text('Recenter motion'),
                subtitle: const Text('Set the current tilt as level'),
                onTap: () {
                  _sensors.recenter();
                  Navigator.pop(context);
                },
              ),
            if (_hardware.hasTilt)
              _sensitivitySlider(
                icon: Icons.screen_rotation_outlined,
                label: 'Tilt sensitivity',
                value: _layout!.tiltSensitivity,
                onChanged: (v) {
                  setState(() => _layout!.tiltSensitivity = v);
                  _layoutRepo.save(_layout!);
                  _sensors.setTiltSensitivity(v);
                  setSheet(() {});
                },
              ),
            if (_hardware.hasGyro)
              _sensitivitySlider(
                icon: Icons.threesixty,
                label: 'Gyro sensitivity',
                value: _layout!.gyroSensitivity,
                onChanged: (v) {
                  setState(() => _layout!.gyroSensitivity = v);
                  _layoutRepo.save(_layout!);
                  _sensors.setGyroSensitivity(v);
                  setSheet(() {});
                },
              ),
            // Solar sensor: a manual brightness slider (phone light sensors vary).
            if (_hardware.hasSolar)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(children: [
                      Icon(Icons.wb_sunny_outlined),
                      SizedBox(width: 12),
                      Text('Sunlight (manual)'),
                    ]),
                    Slider(
                      value: _solarLevel.toDouble(),
                      min: 0,
                      max: 10,
                      divisions: 10,
                      label: '$_solarLevel',
                      onChanged: (v) {
                        setState(() => _solarLevel = v.round());
                        _sensors.setManualSolar(_solarLevel);
                        setSheet(() {});
                      },
                    ),
                  ],
                ),
              ),
            ListTile(
              leading: const Icon(Icons.restart_alt),
              title: const Text('Reset game'),
              onTap: () {
                Navigator.pop(context);
                _core.request(GbaCmd.reset, id: _nextRequestId++);
              },
            ),
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('Exit game'),
              onTap: () {
                Navigator.pop(context);
                _leave();
              },
            ),
          ]),
          ),
        ),
      ),
    );
    _menuOpen = false;
    _applySystemUi(); // a sheet can reveal the bars; re-assert
    if (mounted && !_editing) _core.resume();
  }

  void _enterEditMode() {
    _core.pause();
    setState(() => _editing = true);
  }

  void _commitLayout(Orientation o, GamepadLayout layout, double opacity) {
    final settings = _layout;
    if (settings == null) return;
    settings.setCustom(o, layout);
    settings.opacity = opacity;
    _layoutRepo.save(settings);
    setState(() => _editing = false);
    _applySystemUi();
    _core.resume();
  }

  void _resetLayout(Orientation o) {
    final settings = _layout;
    if (settings == null) return;
    settings.resetToAuto(o); // back to the adaptive default
    _layoutRepo.save(settings);
    setState(() => _editing = false);
    _applySystemUi();
    _core.resume();
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    WidgetsBinding.instance.removeObserver(this);
    _inputSub?.cancel();
    _gamepad.dispose();
    _sensors.dispose(); // unsubscribe sensors + stop the vibration motor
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
    final settings = _layout;
    if (settings == null) {
      return const Scaffold(backgroundColor: Colors.black, body: SizedBox.expand());
    }
    // Keep tilt axis mapping correct as the device rotates.
    _sensors.setOrientation(MediaQuery.of(context).orientation);
    final mq = MediaQuery.of(context);
    final available = mq.size;
    final orientation = mq.orientation;
    // Keep the game and every control clear of cutouts, system bars and the
    // system gesture zones.
    final vp = mq.viewPadding;
    final gi = mq.systemGestureInsets;
    final safe = EdgeInsets.fromLTRB(
      math.max(vp.left, gi.left),
      math.max(vp.top, gi.top),
      math.max(vp.right, gi.right),
      math.max(vp.bottom, gi.bottom),
    );
    final game = GamepadLayout.gameRect(
        available, safe, orientation, GamepadLayout.gbaAspect);
    // The actual frame rectangle: Fit (snapped to physical pixels) or the
    // largest integer multiple of 240x160, computed in physical pixels.
    final drawRect = videoDrawRect(game, mq.devicePixelRatio, settings.videoScaling);
    final layout = settings.resolve(
        orientation, available, safe, GamepadLayout.gbaAspect);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_editing) {
          setState(() => _editing = false);
          _applySystemUi();
          _core.resume();
        } else {
          _leave();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(children: [
          Positioned.fromRect(rect: drawRect, child: _gameImage(settings)),
          Positioned.fill(child: _controls(orientation, layout, settings, game)),
          if (settings.showSpeed && !_editing)
            Positioned(
              top: mq.viewPadding.top + 8,
              left: 8,
              child: PerfOverlay(core: _core),
            ),
        ]),
      ),
    );
  }

  // The game frame, rendered through the video options (scaling + filter +
  // colour correction). Painting is UI-side only, so it never slows emulation.
  Widget _gameImage(LayoutSettings s) {
    final img = _image;
    if (img == null) return const ColoredBox(color: Colors.black);
    return CustomPaint(
      size: Size.infinite,
      painter: GameScreenPainter(
        image: img,
        filter: s.videoFilter,
        intensity: s.filterIntensity,
        colorCorrection: s.colorCorrection,
        shaders: _videoShaders,
      ),
    );
  }

  Widget _controls(
      Orientation orientation, GamepadLayout layout, LayoutSettings settings, Rect game) {
    if (_editing) {
      return GamepadEditor(
        layout: layout,
        opacity: settings.opacity,
        landscape: orientation == Orientation.landscape,
        onCommit: (l, o) => _commitLayout(orientation, l, o),
        onReset: () => _resetLayout(orientation),
      );
    }
    if (_controllerActive) {
      // While a physical controller is in use the on-screen pad hides;
      // touching the screen brings it back.
      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) => setState(() => _controllerActive = false),
        child: const Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Text('Controller connected — tap to show buttons',
                style: TextStyle(color: Colors.white38)),
          ),
        ),
      );
    }
    // Inherits the app's orange-on-black theme (pressed = orange).
    return GbaGamepad(
      layout: layout,
      opacity: settings.opacity,
      haptics: settings.haptics,
      gameRect: game,
      onKeysChanged: _onTouchKeys,
      onFastForward: _toggleFastForward,
      onMenu: _openMenu,
    );
  }
}
