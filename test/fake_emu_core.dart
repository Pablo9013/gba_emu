import 'dart:typed_data';

import 'package:gba_emu/emulator/gba_core.dart';

/// A record of a queued command (save/load state, reset, cheats) the screen
/// pushed to the core.
class FakeRequest {
  FakeRequest(this.cmd, this.path, this.id);
  final int cmd;
  final String? path;
  final int id;
}

/// An in-memory [EmuCore] for widget/unit tests: it records what the screen and
/// [GameSession] ask of the core, so behaviour can be asserted without the
/// native bridge. No emulation happens.
class FakeEmuCore implements EmuCore {
  // Loading / lifecycle.
  final List<String> loaded = []; // rom, save, bios paths in call order
  bool started = false;
  int pauseCount = 0;
  int resumeCount = 0;
  bool disposed = false;

  // Input.
  int keys = 0;
  final List<int> keysHistory = [];

  // Speed / fast-forward.
  double speed = 1.0;
  bool unthrottled = false;

  // Commands.
  final List<FakeRequest> requests = [];

  // Return values the screen checks (all succeed by default).
  bool loadResult = true;
  bool startResult = true;

  // Events the screen will drain via pollEvent(), FIFO.
  final List<GbaEvent> events = [];

  @override
  bool loadRom(String path) {
    loaded.add(path);
    return loadResult;
  }

  @override
  bool loadSave(String path) {
    loaded.add(path);
    return loadResult;
  }

  @override
  bool loadBios(String path) {
    loaded.add(path);
    return loadResult;
  }

  @override
  bool start() {
    started = startResult;
    return startResult;
  }

  @override
  bool pause() {
    pauseCount++;
    return true;
  }

  @override
  bool resume() {
    resumeCount++;
    return true;
  }

  @override
  void setKeys(int buttons) {
    keys = buttons;
    keysHistory.add(buttons);
  }

  @override
  void setSpeed(double multiplier) => speed = multiplier;

  @override
  void setUnthrottled(bool on) => unthrottled = on;

  @override
  bool request(int cmd, {String? path, required int id}) {
    requests.add(FakeRequest(cmd, path, id));
    return true;
  }

  @override
  bool setCheats(String payload, {required int id}) {
    requests.add(FakeRequest(GbaCmd.setCheats, payload, id));
    return true;
  }

  @override
  GbaEvent? pollEvent() => events.isEmpty ? null : events.removeAt(0);

  @override
  ({int seq, Uint8List pixels})? nextFrame(int sinceSeq) => null; // no rendering

  @override
  String get title => '';
  @override
  int get frameCount => 0;
  @override
  int get audioFill => 0;
  @override
  int get audioRingFrames => 0;
  @override
  int get audioUnderruns => 0;
  @override
  int get frameMicros => 0;

  @override
  void setTilt(int x, int y) {}
  @override
  void setGyro(int z) {}
  @override
  void setLuminance(int lux) {}
  @override
  int get rumbleAmplitude => 0;

  // --- link cable -----------------------------------------------------------
  int playerId = -1;
  bool audioMuted = false;
  FakeEmuLink? link;

  @override
  EmuLink? linkLocal(covariant EmuCore other) {
    playerId = 0; // this core is the clock owner
    if (other is FakeEmuCore) other.playerId = 1;
    return link = FakeEmuLink();
  }

  @override
  int get linkPlayerId => playerId;
  @override
  bool get linkWaiting => false;
  int linkDelay = 0; // fake-local: records the last linkSetDelay for assertions
  @override
  void linkSetDelay(int transfers) => linkDelay = transfers;
  @override
  void setAudioMuted(bool muted) => audioMuted = muted;

  @override
  void dispose() => disposed = true;

  // --- test helpers ---------------------------------------------------------

  /// Requests matching [cmd] (e.g. GbaCmd.saveState).
  Iterable<FakeRequest> requestsOf(int cmd) => requests.where((r) => r.cmd == cmd);
}

/// A fake [EmuLink] for the two-game linked-screen tests.
class FakeEmuLink implements EmuLink {
  bool disposed = false;
  @override
  int get players => disposed ? 0 : 2;
  @override
  bool get isReady => !disposed;
  @override
  void dispose() => disposed = true;
}
