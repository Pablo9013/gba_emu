// Drives one running game: the core's lifecycle, frame acquisition/decoding,
// input, app-lifecycle pause/resume, and auto-save. Extracted from
// EmulatorScreen so a single-player screen and the linked (two-game) screen can
// each own one or two sessions without duplicating this logic.
//
// This is UI-agnostic: it holds no BuildContext. The screen pumps [tick] from a
// Ticker, listens for new frames (it's a ChangeNotifier), routes input, and
// forwards app-lifecycle changes. Toasts are delivered via [onToast].

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'game_library.dart';
import 'gba_core.dart';
import 'save_states.dart';

class GameSession extends ChangeNotifier {
  GameSession(
    this.game, {
    this.resume = false,
    EmuCore Function()? coreFactory,
    this.onToast,
  }) : core = (coreFactory ?? GbaCore.new)();

  final GameFiles game;

  /// Load the auto-save slot right after starting (library "Resume").
  final bool resume;

  /// The emulation core this session drives.
  final EmuCore core;

  /// Shows a short message (save/load results). No-op if null.
  final void Function(String message)? onToast;

  /// The newest decoded frame, or null before the first frame.
  ui.Image? image;

  /// Non-null if the game failed to load/start; the screen shows it.
  String? error;

  // Pending state commands by request id: (success message, failure message).
  int _nextRequestId = 1;
  final Map<int, (String, String)> _pending = {};
  // Command acks awaited by a caller (e.g. the v2.1 rollback probe), resolved in
  // [drainEvents]. Separate from toast-only _pending.
  final Map<int, Completer<GbaEvent>> _awaited = {};

  int _lastSeq = -1;
  bool _decoding = false;
  bool _disposed = false;
  bool _paused = false;

  // Touch and controller key masks are OR'd before going to the core.
  int _touchKeys = 0;
  int _controllerKeys = 0;

  /// True while backgrounded (used for lifecycle dedup; also exposed for tests).
  bool get isPaused => _paused;

  // --- lifecycle ------------------------------------------------------------

  /// Loads the ROM, battery save and optional BIOS, starts the emulation thread,
  /// and (on [resume]) queues a load of the auto-save slot. Sets [error] and
  /// stops on the first failure. The caller starts its render Ticker only if
  /// [error] is still null afterwards.
  void start() {
    // Per-game state dir must exist before the core writes the auto slot or we
    // load one on Resume.
    game.states.stateDir.createSync(recursive: true);
    if (!core.loadRom(game.rom.path)) {
      error = 'Could not load ${game.name}. Is it a valid .gba file?';
      return;
    }
    if (!core.loadSave(game.save.path)) {
      error = 'Could not open the save file for ${game.name}.';
      return;
    }
    // Use the user-provided official BIOS if installed; else mGBA's HLE BIOS.
    if (game.bios.existsSync()) core.loadBios(game.bios.path);
    if (!core.start()) {
      error = 'Could not start ${game.name}.';
      return;
    }
    if (resume && game.states.hasAutoSave()) {
      core.request(GbaCmd.loadState,
          path: game.states.stateFile(SaveStateManager.autoSlot).path,
          id: _nextRequestId++); // result ignored: resuming silently
    }
  }

  /// A fresh request id for fire-and-forget commands owned by the screen (cheats,
  /// reset) so they share this session's monotonic counter.
  int newRequestId() => _nextRequestId++;

  /// Issues [cmd] and completes when its ack arrives (via [drainEvents]), or
  /// throws [TimeoutException] after [timeout]. Used by one-shot debug tools that
  /// need the result (e.g. the v2.1 rollback timing probe); keep the display tick
  /// running so events are drained.
  Future<GbaEvent> awaitCommand(int cmd,
      {String? path, Duration timeout = const Duration(seconds: 5)}) {
    final id = _nextRequestId++;
    final completer = Completer<GbaEvent>();
    _awaited[id] = completer;
    core.request(cmd, path: path, id: id);
    return completer.future.timeout(timeout, onTimeout: () {
      _awaited.remove(id);
      throw TimeoutException('command $cmd ($id) timed out');
    });
  }

  // --- display loop (call from the screen's Ticker) -------------------------

  /// Drains command results, then grabs the newest frame (if it changed) and
  /// decodes it. Listeners are notified when a new [image] is ready.
  void tick() {
    drainEvents();
    if (_decoding) return; // a previous frame is still decoding
    final frame = core.nextFrame(_lastSeq);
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
      (decoded) {
        _decoding = false;
        if (_disposed) {
          decoded.dispose();
          return;
        }
        final old = image;
        image = decoded;
        notifyListeners();
        old?.dispose();
      },
    );
  }

  /// Delivers completed command results (save/load acks) as toasts.
  void drainEvents() {
    for (GbaEvent? e = core.pollEvent(); e != null; e = core.pollEvent()) {
      final msgs = _pending.remove(e.id);
      if (msgs != null) onToast?.call(e.ok ? msgs.$1 : msgs.$2);
      _awaited.remove(e.id)?.complete(e);
    }
  }

  // --- input ----------------------------------------------------------------

  void setTouchKeys(int mask) {
    _touchKeys = mask;
    _pushKeys();
  }

  void setControllerKeys(int mask) {
    _controllerKeys = mask;
    _pushKeys();
  }

  void _pushKeys() {
    if (error != null) return;
    core.setKeys(_touchKeys | _controllerKeys);
  }

  // --- app lifecycle --------------------------------------------------------

  /// App went to the background: auto-save (in case the OS kills us) and pause
  /// emulation + audio. Deduped: a no-op if already paused.
  void onBackground() {
    if (_paused) return;
    _paused = true;
    if (error != null) return;
    autoSave(); // queued; the emulation thread flushes it before idling
    core.pause();
  }

  /// App returned to the foreground: resume. Deduped: a no-op if not paused.
  void onForeground() {
    if (!_paused) return;
    _paused = false;
    if (error != null) return;
    core.resume();
  }

  // --- save states ----------------------------------------------------------

  void saveState(int slot) {
    final states = game.states;
    final id = _nextRequestId++;
    final where = slot == SaveStateManager.autoSlot ? 'auto slot' : 'slot $slot';
    _pending[id] = ('Saved to $where', 'Could not save to $where');
    core.request(GbaCmd.saveState, path: states.stateFile(slot).path, id: id);
    writeThumbnail(states.thumbnailFile(slot)); // fire-and-forget
  }

  void loadState(int slot) {
    final states = game.states;
    final id = _nextRequestId++;
    final where = slot == SaveStateManager.autoSlot ? 'auto slot' : 'slot $slot';
    _pending[id] = ('Loaded $where', 'Could not load $where');
    core.request(GbaCmd.loadState, path: states.stateFile(slot).path, id: id);
  }

  /// Auto-save to the auto slot (no toast). [awaitThumbnail] when leaving, so the
  /// PNG is written while the frame image is still alive.
  Future<void> autoSave({bool awaitThumbnail = false}) async {
    if (error != null) return;
    final states = game.states;
    core.request(GbaCmd.saveState,
        path: states.stateFile(SaveStateManager.autoSlot).path,
        id: _nextRequestId++);
    final thumb = writeThumbnail(states.thumbnailFile(SaveStateManager.autoSlot));
    if (awaitThumbnail) await thumb;
  }

  /// Encodes the current frame to a PNG thumbnail at [dest]. Best-effort.
  Future<void> writeThumbnail(File dest) async {
    final img = image;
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

  @override
  void dispose() {
    _disposed = true;
    core.dispose(); // stops the thread, drains the queue, flushes the save
    image?.dispose();
    super.dispose();
  }
}
