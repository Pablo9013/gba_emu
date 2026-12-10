// Dart wrapper over native/gba_bridge.h via dart:ffi.
//
// v0.5: the core runs on its own native emulation thread. This class is a thin,
// synchronous shim over the thread-safe C API — it never blocks the UI isolate.
// Video is pulled once per vsync with [nextFrame]; state-save/load results come
// back through [pollEvent].

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Button bits, matching GBA_BTN_* in gba_bridge.h.
abstract final class GbaButton {
  static const a = 1 << 0;
  static const b = 1 << 1;
  static const select = 1 << 2;
  static const start = 1 << 3;
  static const right = 1 << 4;
  static const left = 1 << 5;
  static const up = 1 << 6;
  static const down = 1 << 7;
  static const r = 1 << 8;
  static const l = 1 << 9;
}

/// Outcome of [GbaCore.applyPatch].
enum PatchResult {
  ok,

  /// The patch is for a different version of the ROM (UPS/BPS checksum failed).
  mismatch,

  /// A file error, or an invalid/corrupt patch.
  failed,
}

/// Command codes for [GbaCore.request], matching GBA_CMD_* in gba_bridge.h.
abstract final class GbaCmd {
  static const saveState = 1;
  static const loadState = 2;
  static const reset = 3;
  static const setCheats = 4;
  static const peek = 5;
  static const poke = 6;

  /// v2.1 study: measure snapshot size/time + resim cost on-device. Results are
  /// read back via [GbaCore.rollbackProbe] once the ack event lands.
  static const rollbackProbe = 7;
}

/// Result of a completed command (see [GbaCore.pollEvent]).
class GbaEvent {
  const GbaEvent(this.id, this.cmd, this.ok, this.value);
  final int id;
  final int cmd;
  final bool ok;

  /// The read value for a [GbaCmd.peek]; 0 for other commands.
  final int value;
}

final class _GbaEmu extends Opaque {}

final class _GbaLink extends Opaque {}

final class _NativeEvent extends Struct {
  @Uint32()
  external int id;
  @Int32()
  external int cmd;
  @Int32()
  external int ok;
  @Uint32()
  external int value;
}

typedef _CreateC = Pointer<_GbaEmu> Function();
typedef _VoidEmuC = Void Function(Pointer<_GbaEmu>);
typedef _VoidEmu = void Function(Pointer<_GbaEmu>);
typedef _PathC = Int32 Function(Pointer<_GbaEmu>, Pointer<Utf8>);
typedef _Path = int Function(Pointer<_GbaEmu>, Pointer<Utf8>);
typedef _IntEmuC = Int32 Function(Pointer<_GbaEmu>);
typedef _IntEmu = int Function(Pointer<_GbaEmu>);
typedef _SetKeysC = Void Function(Pointer<_GbaEmu>, Uint32);
typedef _SetKeys = void Function(Pointer<_GbaEmu>, int);
typedef _SetSpeedC = Int32 Function(Pointer<_GbaEmu>, Float);
typedef _SetSpeed = int Function(Pointer<_GbaEmu>, double);
typedef _SetIntC = Int32 Function(Pointer<_GbaEmu>, Int32);
typedef _SetInt = int Function(Pointer<_GbaEmu>, int);
typedef _RequestC = Int32 Function(Pointer<_GbaEmu>, Int32, Pointer<Utf8>, Uint32);
typedef _Request = int Function(Pointer<_GbaEmu>, int, Pointer<Utf8>, int);
typedef _PollC = Int32 Function(Pointer<_GbaEmu>, Pointer<_NativeEvent>);
typedef _Poll = int Function(Pointer<_GbaEmu>, Pointer<_NativeEvent>);
typedef _AcquireC = Pointer<Uint32> Function(Pointer<_GbaEmu>, Pointer<Uint32>);
typedef _Acquire = Pointer<Uint32> Function(Pointer<_GbaEmu>, Pointer<Uint32>);
typedef _TitleC = Pointer<Utf8> Function(Pointer<_GbaEmu>);
typedef _FrameCountC = Uint32 Function(Pointer<_GbaEmu>);
typedef _ApplyPatchC = Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _ApplyPatch = int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
// Cartridge hardware (M3).
typedef _SetTiltC = Void Function(Pointer<_GbaEmu>, Int32, Int32);
typedef _SetTilt = void Function(Pointer<_GbaEmu>, int, int);
typedef _SetVoidIntC = Void Function(Pointer<_GbaEmu>, Int32);
typedef _SetVoidInt = void Function(Pointer<_GbaEmu>, int);
typedef _SetRtcC = Void Function(Pointer<_GbaEmu>, Int64);
typedef _SetRtc = void Function(Pointer<_GbaEmu>, int);
typedef _OverrideHwC = Int32 Function(Pointer<Utf8>);
typedef _OverrideHw = int Function(Pointer<Utf8>);
// Link cable (v2.0 M1).
typedef _LinkCreateC = Pointer<_GbaLink> Function(Pointer<_GbaEmu>, Pointer<_GbaEmu>);
typedef _LinkCreate = Pointer<_GbaLink> Function(Pointer<_GbaEmu>, Pointer<_GbaEmu>);
typedef _LinkDestroyC = Void Function(Pointer<_GbaLink>);
typedef _LinkDestroy = void Function(Pointer<_GbaLink>);
typedef _LinkPlayersC = Int32 Function(Pointer<_GbaLink>);
typedef _LinkPlayers = int Function(Pointer<_GbaLink>);
// Network link (v2.0 M2): per-emu, over TCP.
typedef _NetCreateC = Int32 Function(Pointer<_GbaEmu>, Int32, Pointer<Utf8>, Int32);
typedef _NetCreate = int Function(Pointer<_GbaEmu>, int, Pointer<Utf8>, int);
// BT2: create a link over a Bluetooth RFCOMM transport; returns the ByteTransport handle.
typedef _NetCreateBtC = Int64 Function(Pointer<_GbaEmu>, Int32, Pointer<Utf8>);
typedef _NetCreateBt = int Function(Pointer<_GbaEmu>, int, Pointer<Utf8>);
typedef _NetPartnerC = Pointer<Utf8> Function(Pointer<_GbaEmu>);
// v2.1 study tooling: trace capture + rollback cost probe.
typedef _VoidPathC = Void Function(Pointer<_GbaEmu>, Pointer<Utf8>);
typedef _VoidPath = void Function(Pointer<_GbaEmu>, Pointer<Utf8>);

DynamicLibrary _openBridge() {
  if (Platform.isAndroid || Platform.isLinux) {
    return DynamicLibrary.open('libgbabridge.so');
  }
  if (Platform.isIOS || Platform.isMacOS) {
    // Linked statically into the app binary (iOS port, v1.5).
    return DynamicLibrary.process();
  }
  throw UnsupportedError('gba_bridge is not built for ${Platform.operatingSystem}');
}

class _Bindings {
  _Bindings(DynamicLibrary lib)
      : create = lib.lookupFunction<_CreateC, _CreateC>('gba_create'),
        destroy = lib.lookupFunction<_VoidEmuC, _VoidEmu>('gba_destroy'),
        loadRom = lib.lookupFunction<_PathC, _Path>('gba_load_rom'),
        loadSave = lib.lookupFunction<_PathC, _Path>('gba_load_save'),
        loadBios = lib.lookupFunction<_PathC, _Path>('gba_load_bios'),
        start = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_start'),
        pause = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_pause'),
        resume = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_resume'),
        stop = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_stop'),
        setKeys = lib.lookupFunction<_SetKeysC, _SetKeys>('gba_set_keys'),
        setSpeed = lib.lookupFunction<_SetSpeedC, _SetSpeed>('gba_set_speed'),
        setUnthrottled = lib.lookupFunction<_SetIntC, _SetInt>('gba_set_unthrottled'),
        request = lib.lookupFunction<_RequestC, _Request>('gba_request'),
        pollEvent = lib.lookupFunction<_PollC, _Poll>('gba_poll_event'),
        acquireFrame = lib.lookupFunction<_AcquireC, _Acquire>('gba_acquire_frame'),
        gameTitle = lib.lookupFunction<_TitleC, _TitleC>('gba_game_title'),
        frameCount = lib.lookupFunction<_FrameCountC, _IntEmu>('gba_frame_count'),
        audioSampleRate = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_audio_sample_rate'),
        audioFill = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_audio_fill'),
        audioRingFrames = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_audio_ring_frames'),
        audioUnderruns = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_audio_underruns'),
        frameMicros = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_frame_micros'),
        applyPatch = lib.lookupFunction<_ApplyPatchC, _ApplyPatch>('gba_apply_patch'),
        setTilt = lib.lookupFunction<_SetTiltC, _SetTilt>('gba_set_tilt'),
        setGyro = lib.lookupFunction<_SetVoidIntC, _SetVoidInt>('gba_set_gyro'),
        setLuminance = lib.lookupFunction<_SetVoidIntC, _SetVoidInt>('gba_set_luminance'),
        setRtcOverride = lib.lookupFunction<_SetRtcC, _SetRtc>('gba_set_rtc_override'),
        rumbleAmplitude = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_rumble_amplitude'),
        overrideHw = lib.lookupFunction<_OverrideHwC, _OverrideHw>('gba_override_hw'),
        linkLocalCreate = lib.lookupFunction<_LinkCreateC, _LinkCreate>('gba_link_local_create'),
        linkDestroy = lib.lookupFunction<_LinkDestroyC, _LinkDestroy>('gba_link_destroy'),
        linkPlayers = lib.lookupFunction<_LinkPlayersC, _LinkPlayers>('gba_link_players'),
        linkPlayerId = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_link_player_id'),
        linkWaiting = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_link_waiting'),
        setAudioMuted = lib.lookupFunction<_SetVoidIntC, _SetVoidInt>('gba_set_audio_muted'),
        linkNetCreate = lib.lookupFunction<_NetCreateC, _NetCreate>('gba_link_net_create'),
        linkNetCreateBt = lib.lookupFunction<_NetCreateBtC, _NetCreateBt>('gba_link_net_create_bt'),
        linkNetDestroy = lib.lookupFunction<_VoidEmuC, _VoidEmu>('gba_link_net_destroy'),
        linkNetState = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_link_net_state'),
        linkNetRtt = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_link_net_rtt'),
        linkNetPartner = lib.lookupFunction<_NetPartnerC, _NetPartnerC>('gba_link_net_partner'),
        linkNetPingStart = lib.lookupFunction<_VoidEmuC, _VoidEmu>('gba_link_net_ping_start'),
        linkNetRttPct = lib.lookupFunction<_SetIntC, _SetInt>('gba_link_net_rtt_pct'),
        linkNetPingCount = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_link_net_ping_count'),
        linkNetTookReset = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_link_net_took_reset'),
        linkNetTraceStart = lib.lookupFunction<_VoidPathC, _VoidPath>('gba_link_net_trace_start'),
        linkNetTraceStop = lib.lookupFunction<_VoidEmuC, _VoidEmu>('gba_link_net_trace_stop'),
        linkNetTraceCount = lib.lookupFunction<_FrameCountC, _IntEmu>('gba_link_net_trace_count'),
        rollbackProbeBytes = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_rollback_probe_bytes'),
        rollbackProbeSnapUs = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_rollback_probe_snap_us'),
        rollbackProbeFrameUs = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_rollback_probe_frame_us');

  final _CreateC create;
  final _VoidEmu destroy;
  final _Path loadRom;
  final _Path loadSave;
  final _Path loadBios;
  final _IntEmu start;
  final _IntEmu pause;
  final _IntEmu resume;
  final _IntEmu stop;
  final _SetKeys setKeys;
  final _SetSpeed setSpeed;
  final _SetInt setUnthrottled;
  final _Request request;
  final _Poll pollEvent;
  final _Acquire acquireFrame;
  final _TitleC gameTitle;
  final _IntEmu frameCount;
  final _IntEmu audioSampleRate;
  final _IntEmu audioFill;
  final _IntEmu audioRingFrames;
  final _IntEmu audioUnderruns;
  final _IntEmu frameMicros;
  final _ApplyPatch applyPatch;
  final _SetTilt setTilt;
  final _SetVoidInt setGyro;
  final _SetVoidInt setLuminance;
  final _SetRtc setRtcOverride;
  final _IntEmu rumbleAmplitude;
  final _OverrideHw overrideHw;
  final _LinkCreate linkLocalCreate;
  final _LinkDestroy linkDestroy;
  final _LinkPlayers linkPlayers;
  final _IntEmu linkPlayerId;
  final _IntEmu linkWaiting;
  final _SetVoidInt setAudioMuted;
  final _NetCreate linkNetCreate;
  final _NetCreateBt linkNetCreateBt;
  final _VoidEmu linkNetDestroy;
  final _IntEmu linkNetState;
  final _IntEmu linkNetRtt;
  final _NetPartnerC linkNetPartner;
  final _VoidEmu linkNetPingStart;
  final _SetInt linkNetRttPct;
  final _IntEmu linkNetPingCount;
  final _IntEmu linkNetTookReset;
  final _VoidPath linkNetTraceStart;
  final _VoidEmu linkNetTraceStop;
  final _IntEmu linkNetTraceCount;
  final _IntEmu rollbackProbeBytes;
  final _IntEmu rollbackProbeSnapUs;
  final _IntEmu rollbackProbeFrameUs;
}

/// A snapshot of emulation performance for the on-screen overlay.
class PerfStats {
  const PerfStats({
    required this.fps,
    required this.audioFill,
    required this.audioRingFrames,
    required this.underruns,
    required this.frameMicros,
  });

  final double fps; // emulated frames/second over the last sample window
  final int audioFill; // audio frames currently queued
  final int audioRingFrames; // audio ring capacity, in frames
  final int underruns; // cumulative audio underruns
  final int frameMicros; // average emulation compute time per frame

  /// GBA target refresh rate.
  static const double targetFps = GbaCore.framesPerSecond;

  double get speedPercent => fps / targetFps * 100;
  double get bufferPercent =>
      audioRingFrames > 0 ? audioFill / audioRingFrames * 100 : 0;
  double get frameMillis => frameMicros / 1000.0;
}

/// Which special cartridge peripherals a game has, from mGBA's override
/// database (see [GbaCore.hardwareForCode]). Used to show only the relevant
/// in-game controls (e.g. the solar slider only for solar games).
class CartridgeHardware {
  const CartridgeHardware(this.flags);

  /// Raw GBA_HW_* bitmask from the bridge.
  final int flags;

  static const int _rtc = 1, _rumble = 2, _light = 4, _gyro = 8, _tilt = 16;

  bool get hasRtc => flags & _rtc != 0;
  bool get hasRumble => flags & _rumble != 0;
  bool get hasSolar => flags & _light != 0;
  bool get hasGyro => flags & _gyro != 0;
  bool get hasTilt => flags & _tilt != 0;

  /// Motion control of either kind (tilt or gyro) — both use the "Recenter"
  /// action and read device motion sensors.
  bool get hasMotion => hasTilt || hasGyro;
  bool get hasAny => flags != 0;
}

final _Bindings _bindings = _Bindings(_openBridge());

/// The narrow slice of a running GBA core that the emulator UI depends on: the
/// [EmulatorScreen], the [GameSession] that drives it, and the collaborators it
/// hands the core to ([PerfOverlay], [CartridgeSensors]). [GbaCore] is the real
/// implementation over the native bridge; tests supply a fake so the screen and
/// session logic can be exercised without `libgbabridge`.
abstract interface class EmuCore {
  // Loading (while stopped). True on success.
  bool loadRom(String path);
  bool loadSave(String path);
  bool loadBios(String path);

  // Emulation-thread control. True on success.
  bool start();
  bool pause();
  bool resume();

  // Input + speed.
  void setKeys(int buttons);
  void setSpeed(double multiplier);
  void setUnthrottled(bool on);

  // Commands (save/load state, reset, cheats) and their results.
  bool request(int cmd, {String? path, required int id});
  bool setCheats(String payload, {required int id});
  GbaEvent? pollEvent();

  // The newest frame if it changed since [sinceSeq], else null.
  ({int seq, Uint8List pixels})? nextFrame(int sinceSeq);

  // Info + performance stats (for the overlay).
  String get title;
  int get frameCount;
  int get audioFill;
  int get audioRingFrames;
  int get audioUnderruns;
  int get frameMicros;

  // Cartridge hardware, written from CartridgeSensors.
  void setTilt(int x, int y);
  void setGyro(int z);
  void setLuminance(int lux);
  int get rumbleAmplitude;

  // --- link cable (v2.0 M1) ---
  /// Links this core (player 0) with [other] (player 1); null if they can't be
  /// linked. See [GbaCore.linkLocal].
  EmuLink? linkLocal(covariant EmuCore other);

  /// This core's assigned link player id (0 = clock owner), or -1 when solo.
  int get linkPlayerId;

  /// True while parked waiting for the link partner.
  bool get linkWaiting;

  /// Mute/unmute this core's audio (the inactive linked game is muted).
  void setAudioMuted(bool muted);

  void dispose();
}

/// State of a network link session (v2.0 M2), matching enum GbaNetState in the
/// bridge (native -1 "no link" maps to [none]).
enum NetLinkState {
  none,
  connecting,
  ready,
  rejected,
  lost;

  static NetLinkState fromCode(int code) => switch (code) {
        0 => NetLinkState.connecting,
        1 => NetLinkState.ready,
        2 => NetLinkState.rejected,
        3 => NetLinkState.lost,
        _ => NetLinkState.none,
      };
}

/// A live link-cable session between two [EmuCore]s. [GbaLink] is the real one.
abstract interface class EmuLink {
  /// Players currently attached (2 once both sides are up).
  int get players;

  /// Both cores attached and exchanging.
  bool get isReady;

  /// Ends the session; the cores keep running, now solo.
  void dispose();
}

/// One emulated Game Boy Advance running on a native thread. Call [dispose]
/// when done (it stops the thread and frees everything).
class GbaCore implements EmuCore {
  GbaCore() : _emu = _bindings.create() {
    if (_emu == nullptr) {
      throw StateError('gba_create failed');
    }
    _seqOut = calloc<Uint32>();
    _event = calloc<_NativeEvent>();
  }

  static const screenWidth = 240;
  static const screenHeight = 160;
  static const _pixelBytes = screenWidth * screenHeight * 4;

  /// GBA refresh rate: 16.78 MHz / 280,896 cycles per frame.
  static const framesPerSecond = 59.7275;

  /// Applies an IPS/UPS/BPS [patch] to [rom], writing the patched ROM to [out].
  /// Standalone (no running core). Used to turn a romhack / translation patch
  /// into a playable ROM. [PatchResult.mismatch] means the patch is for a
  /// different version of the ROM (UPS/BPS checksum failed).
  static PatchResult applyPatch(String rom, String patch, String out) {
    final r = rom.toNativeUtf8();
    final p = patch.toNativeUtf8();
    final o = out.toNativeUtf8();
    try {
      return switch (_bindings.applyPatch(r, p, o)) {
        0 => PatchResult.ok, // GBA_OK
        -5 => PatchResult.mismatch, // GBA_ERR_PATCH_MISMATCH
        _ => PatchResult.failed,
      };
    } finally {
      malloc.free(r);
      malloc.free(p);
      malloc.free(o);
    }
  }

  final Pointer<_GbaEmu> _emu;
  late final Pointer<Uint32> _seqOut;
  late final Pointer<_NativeEvent> _event;
  bool _disposed = false;

  // Loading (call while stopped). True on success (native GBA_OK == 0).
  @override
  bool loadRom(String path) => _withPath(path, _bindings.loadRom);
  @override
  bool loadSave(String path) => _withPath(path, _bindings.loadSave);
  @override
  bool loadBios(String path) => _withPath(path, _bindings.loadBios);

  // Emulation-thread control. True on success.
  @override
  bool start() => _bindings.start(_check()) == 0;
  @override
  bool pause() => _bindings.pause(_check()) == 0;
  @override
  bool resume() => _bindings.resume(_check()) == 0;
  bool stop() => _bindings.stop(_check()) == 0;

  @override
  void setKeys(int buttons) => _bindings.setKeys(_check(), buttons);
  @override
  void setSpeed(double multiplier) => _bindings.setSpeed(_check(), multiplier);
  @override
  void setUnthrottled(bool on) => _bindings.setUnthrottled(_check(), on ? 1 : 0);

  /// Queues a [GbaCmd]; the result arrives via [pollEvent] with the same [id].
  @override
  bool request(int cmd, {String? path, required int id}) {
    final native = (path ?? '').toNativeUtf8();
    try {
      return _bindings.request(_check(), cmd, native, id) == 0;
    } finally {
      malloc.free(native);
    }
  }

  /// Returns one completed command result, or null if none are pending.
  @override
  GbaEvent? pollEvent() {
    if (_bindings.pollEvent(_check(), _event) != 1) {
      return null;
    }
    final e = _event.ref;
    return GbaEvent(e.id, e.cmd, e.ok == 1, e.value);
  }

  /// Replaces the active cheats with [payload] (see GBA_CMD_SET_CHEATS: one set
  /// per cheat, sets separated by a blank line). An empty payload clears them.
  /// Fire-and-forget; the ack arrives via [pollEvent] with [id].
  @override
  bool setCheats(String payload, {required int id}) =>
      request(GbaCmd.setCheats, path: payload, id: id);

  /// The newest frame if it changed since [sinceSeq], else null. The returned
  /// pixels are a fresh copy (RGBA8888), safe to hand to async decoders.
  @override
  ({int seq, Uint8List pixels})? nextFrame(int sinceSeq) {
    final p = _bindings.acquireFrame(_check(), _seqOut);
    final seq = _seqOut.value;
    if (p == nullptr || seq == sinceSeq) {
      return null;
    }
    final view = p.cast<Uint8>().asTypedList(_pixelBytes);
    return (seq: seq, pixels: Uint8List.fromList(view));
  }

  @override
  String get title => _bindings.gameTitle(_check()).toDartString();
  @override
  int get frameCount => _bindings.frameCount(_check());
  int get audioSampleRate => _bindings.audioSampleRate(_check());
  @override
  int get audioFill => _bindings.audioFill(_check());
  @override
  int get audioRingFrames => _bindings.audioRingFrames(_check());
  @override
  int get audioUnderruns => _bindings.audioUnderruns(_check());
  @override
  int get frameMicros => _bindings.frameMicros(_check());

  // --- Cartridge hardware (M3) ----------------------------------------------
  // Setters take values already scaled to mGBA's fixed-point (done in Dart so
  // the tuning lives here). Lock-free; safe to call every sensor update.

  /// Tilt (accelerometer) cartridges, e.g. Yoshi — Universal Gravitation.
  @override
  void setTilt(int x, int y) => _bindings.setTilt(_check(), x, y);

  /// Gyro cartridges, e.g. WarioWare: Twisted! (rotation about Z).
  @override
  void setGyro(int z) => _bindings.setGyro(_check(), z);

  /// Solar sensor level: 0 = full brightness .. 255 = darkness (GBA convention).
  @override
  void setLuminance(int lux) => _bindings.setLuminance(_check(), lux);

  /// Force the RTC to a Unix time, or pass 0 to track the real device clock.
  void setRtcOverride(int unixTime) => _bindings.setRtcOverride(_check(), unixTime);

  /// Rumble strength the running game is requesting, 0..255.
  @override
  int get rumbleAmplitude => _bindings.rumbleAmplitude(_check());

  // --- Link cable (v2.0 M1) -------------------------------------------------

  /// Links this core (becomes player 0, the clock owner) with [other] (player 1)
  /// for local link-cable play. Both cores must be running. Returns a [GbaLink]
  /// to control the session, or null if they can't be linked. Call
  /// [GbaLink.dispose] to end the session (both cores then run solo again).
  @override
  GbaLink? linkLocal(covariant GbaCore other) {
    final link = _bindings.linkLocalCreate(_check(), other._check());
    return link == nullptr ? null : GbaLink._(link, this, other);
  }

  /// This core's assigned link player id (0 = clock owner, 1 = guest), or -1
  /// when not linked.
  @override
  int get linkPlayerId => _bindings.linkPlayerId(_check());

  /// True while this core is parked waiting for its link partner (overlay hint).
  @override
  bool get linkWaiting => _bindings.linkWaiting(_check()) != 0;

  /// Mutes/unmutes this core's audio. While linked, only the active game's sound
  /// plays, so the inactive one is muted (it then runs clock-timed at 1.0x).
  @override
  void setAudioMuted(bool muted) => _bindings.setAudioMuted(_check(), muted ? 1 : 0);

  // --- Network link (v2.0 M2) -----------------------------------------------
  // Per-core TCP link to a peer on another device (see docs/link-protocol.md).
  // Non-blocking: start it, then poll [netState]. M3 wires this into the link UI;
  // for M2 the debug Link-test screen uses it directly.

  /// Starts a network link on this (running) core. [isHost] listens on [port] as
  /// player 0 (clock owner); otherwise connects to [host]:[port] as player 1.
  /// Returns true if the socket thread started. Poll [netState] for progress.
  bool linkNet(String host, int port, {required bool isHost}) {
    final h = host.toNativeUtf8();
    try {
      return _bindings.linkNetCreate(_check(), isHost ? 1 : 0, h, port) == 0; // GBA_OK
    } finally {
      malloc.free(h);
    }
  }

  /// BT2: create a link whose byte stream is a connected Bluetooth RFCOMM socket. The
  /// RFCOMM socket is connected by the Kotlin side; this builds the native link and
  /// returns the ByteTransport handle to hand back to the Kotlin pump (via `attach`),
  /// or 0 on failure. Poll [netState] for progress, like [linkNet].
  int linkNetBt({required bool isHost, required String name}) {
    final n = name.toNativeUtf8();
    try {
      return _bindings.linkNetCreateBt(_check(), isHost ? 1 : 0, n);
    } finally {
      malloc.free(n);
    }
  }

  /// Ends the network link (sends BYE, detaches the driver, joins the socket
  /// thread). Safe to call if there is no link.
  void linkNetDestroy() => _bindings.linkNetDestroy(_check());

  /// Current network link state (connecting / ready / rejected / lost / none).
  NetLinkState get netState => NetLinkState.fromCode(_bindings.linkNetState(_check()));

  /// Smoothed round-trip time in ms for the overlay, or -1 before the first ACK.
  int get netRtt => _bindings.linkNetRtt(_check());

  /// The partner's HELLO name (device + game), or "" until connected.
  String get netPartner => _bindings.linkNetPartner(_check()).toDartString();

  /// Starts the synthetic RTT ping load on a READY link (debug Link-test screen).
  /// No game needed — host streams round-trips, guest echoes, one in flight.
  void netPingStart() => _bindings.linkNetPingStart(_check());

  /// RTT (ms) at percentile [pctX100] (5000 median, 9500 p95, 10000 max), or -1.
  int netRttPct(int pctX100) => _bindings.linkNetRttPct(_check(), pctX100);

  /// Total ping round-trips measured so far.
  int get netPingCount => _bindings.linkNetPingCount(_check());

  /// True (once) if a game reset or save-state load just force-detached the link
  /// — a live link can't survive either, so the core drops the SIO driver to
  /// avoid a frozen stale handshake and asks us to finish the teardown
  /// ([linkNetDestroy]). Self-clearing: reports each teardown exactly once.
  bool get netTookReset => _bindings.linkNetTookReset(_check()) != 0;

  /// v2.1 study: start recording every link transfer (emulated cycle, both
  /// 16-bit words, SIO mode) as CSV to [path]. One file per session; call
  /// [netTraceStop] to flush and close. No-op if there's no active net link.
  void netTraceStart(String path) {
    final p = path.toNativeUtf8();
    try {
      _bindings.linkNetTraceStart(_check(), p);
    } finally {
      malloc.free(p);
    }
  }

  /// Stops and closes the link-transfer trace started by [netTraceStart].
  void netTraceStop() => _bindings.linkNetTraceStop(_check());

  /// Transfers written to the active trace so far (0 if not recording).
  int get netTraceCount => _bindings.linkNetTraceCount(_check());

  /// Results of the last [GbaCmd.rollbackProbe]: full-snapshot size (bytes),
  /// snapshot time (µs), and single-frame resimulation time (µs). Read once the
  /// probe's ack arrives via [pollEvent]. All 0 before the first probe.
  ({int bytes, int snapUs, int frameUs}) get rollbackProbe => (
        bytes: _bindings.rollbackProbeBytes(_check()),
        snapUs: _bindings.rollbackProbeSnapUs(_check()),
        frameUs: _bindings.rollbackProbeFrameUs(_check()),
      );

  /// Which cartridge peripherals a game has, from mGBA's override database,
  /// looked up by its 4-char game code. Doesn't need a running core.
  static CartridgeHardware hardwareForCode(String gameCode) {
    final c = gameCode.toNativeUtf8();
    try {
      return CartridgeHardware(_bindings.overrideHw(c));
    } finally {
      malloc.free(c);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _bindings.destroy(_emu); // stops the thread and flushes the battery save
    calloc.free(_seqOut);
    calloc.free(_event);
  }

  Pointer<_GbaEmu> _check() {
    if (_disposed) throw StateError('GbaCore used after dispose');
    return _emu;
  }

  bool _withPath(String path, _Path fn) {
    final native = path.toNativeUtf8();
    try {
      return fn(_check(), native) == 0; // GBA_OK == 0
    } finally {
      malloc.free(native);
    }
  }
}

/// A local link-cable session between two running [GbaCore]s (v2.0 M1). The
/// cores keep their own emulation threads; the native bridge keeps them in
/// cycle-lockstep. Create via [GbaCore.linkLocal]; call [dispose] to end it.
class GbaLink implements EmuLink {
  GbaLink._(this._link, this.owner, this.guest);

  final Pointer<_GbaLink> _link;

  /// The clock owner (player 0) and the guest (player 1).
  final GbaCore owner;
  final GbaCore guest;
  bool _disposed = false;

  /// Players currently attached to the link (2 once both sides are up).
  @override
  int get players => _disposed ? 0 : _bindings.linkPlayers(_link);

  /// Both cores attached and exchanging.
  @override
  bool get isReady => players >= 2;

  /// Ends the session and frees it; [owner] and [guest] keep running, now solo.
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _bindings.linkDestroy(_link);
  }
}
