// together_core.dart — Dart FFI binding for the v2.2 "Together" netplay engine
// (native gba_together_bridge.c). The engine runs both consoles on its own native thread;
// here we just set the local player's keys, feed remote inputs (from the transport), and
// pull the local console's latest frame to render — the same handoff shape as GbaCore.
// Android/Linux only (where libgbabridge is a shared lib); a no-op elsewhere. In a release
// build the native side is compiled out (stubs return NULL), so start() yields null.

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const int _pixels = 240 * 160;

final class _Session extends Opaque {}

typedef _StartC = Pointer<_Session> Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Int32, Int32, Int32);
typedef _Start = Pointer<_Session> Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, int, int, int);
typedef _StartNetC = Pointer<_Session> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Int32, Pointer<Utf8>, Int32, Uint32, Pointer<Utf8>, Int32);
typedef _StartNet = Pointer<_Session> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, int, Pointer<Utf8>, int, int, Pointer<Utf8>, int);
typedef _StartNetBtC = Pointer<_Session> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Int32, Uint32, Pointer<Utf8>, Int32);
typedef _StartNetBt = Pointer<_Session> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, int, int, Pointer<Utf8>, int);
typedef _I64C = Int64 Function(Pointer<_Session>);
typedef _I64 = int Function(Pointer<_Session>);
typedef _IntC = Int32 Function(Pointer<_Session>);
typedef _Int = int Function(Pointer<_Session>);
typedef _NameC = Pointer<Utf8> Function(Pointer<_Session>);
typedef _Name = Pointer<Utf8> Function(Pointer<_Session>);
typedef _StopC = Void Function(Pointer<_Session>);
typedef _Stop = void Function(Pointer<_Session>);
typedef _SetKeysC = Void Function(Pointer<_Session>, Uint32);
typedef _SetKeys = void Function(Pointer<_Session>, int);
typedef _FeedC = Void Function(Pointer<_Session>, Uint32, Uint32);
typedef _Feed = void Function(Pointer<_Session>, int, int);
typedef _AcquireC = Pointer<Uint32> Function(Pointer<_Session>, Pointer<Uint32>);
typedef _Acquire = Pointer<Uint32> Function(Pointer<_Session>, Pointer<Uint32>);
typedef _U32C = Uint32 Function(Pointer<_Session>);
typedef _U32 = int Function(Pointer<_Session>);

class _Bind {
  _Bind(DynamicLibrary lib)
      : start = lib.lookupFunction<_StartC, _Start>('gba_together_session_start'),
        startNet = lib.lookupFunction<_StartNetC, _StartNet>('gba_together_session_start_net'),
        startNetBt = lib.lookupFunction<_StartNetBtC, _StartNetBt>('gba_together_session_start_net_bt'),
        btTransport = lib.lookupFunction<_I64C, _I64>('gba_together_session_bt_transport'),
        stop = lib.lookupFunction<_StopC, _Stop>('gba_together_session_stop'),
        setKeys = lib.lookupFunction<_SetKeysC, _SetKeys>('gba_together_session_set_keys'),
        feedRemote = lib.lookupFunction<_FeedC, _Feed>('gba_together_session_feed_remote'),
        acquire = lib.lookupFunction<_AcquireC, _Acquire>('gba_together_session_acquire_frame'),
        head = lib.lookupFunction<_U32C, _U32>('gba_together_session_head'),
        confirmed = lib.lookupFunction<_U32C, _U32>('gba_together_session_confirmed'),
        rollbacks = lib.lookupFunction<_U32C, _U32>('gba_together_session_rollbacks'),
        netState = lib.lookupFunction<_IntC, _Int>('gba_together_session_net_state'),
        rttMs = lib.lookupFunction<_IntC, _Int>('gba_together_session_rtt_ms'),
        delay = lib.lookupFunction<_IntC, _Int>('gba_together_session_delay'),
        desyncs = lib.lookupFunction<_U32C, _U32>('gba_together_session_desyncs'),
        hashChecks = lib.lookupFunction<_U32C, _U32>('gba_together_session_hash_checks'),
        partnerName = lib.lookupFunction<_NameC, _Name>('gba_together_session_partner_name');
  final _Start start;
  final _StartNet startNet;
  final _StartNetBt startNetBt;
  final _I64 btTransport;
  final _Stop stop;
  final _SetKeys setKeys;
  final _Feed feedRemote;
  final _Acquire acquire;
  final _U32 head, confirmed, rollbacks, desyncs, hashChecks;
  final _Int netState, rttMs, delay;
  final _Name partnerName;
}

DynamicLibrary _open() =>
    (Platform.isIOS || Platform.isMacOS) ? DynamicLibrary.process() : DynamicLibrary.open('libgbabridge.so');

/// A running Together session: both consoles emulated on a native thread, synced by inputs.
class TogetherSession {
  TogetherSession._(this._b, this._h, this._seq);

  final _Bind _b;
  final Pointer<_Session> _h;
  final Pointer<Uint32> _seq;

  /// Start a session. Player [localPlayer] (0/1) drives its console with local input; the
  /// other is driven by [feedRemote]. Returns null if unsupported/compiled-out.
  static TogetherSession? start({
    required String romA,
    String? saveA,
    required String romB,
    String? saveB,
    required int localPlayer,
    int inputDelay = 2,
    bool soloIdle = false,
  }) {
    if (!(Platform.isAndroid || Platform.isLinux)) return null;
    final b = _Bind(_open());
    final a0 = romA.toNativeUtf8();
    final a1 = (saveA ?? '').toNativeUtf8();
    final b0 = romB.toNativeUtf8();
    final b1 = (saveB ?? '').toNativeUtf8();
    try {
      final h = b.start(a0, saveA == null ? nullptr : a1, b0, saveB == null ? nullptr : b1,
          localPlayer, inputDelay, soloIdle ? 1 : 0);
      if (h == nullptr) return null;
      return TogetherSession._(b, h, calloc<Uint32>());
    } finally {
      malloc.free(a0); malloc.free(a1); malloc.free(b0); malloc.free(b1);
    }
  }

  /// Start a networked session (I2.3): per-frame inputs cross the real Wi-Fi transport.
  /// [role] 0 = host (binds [port]), 1 = guest (connects to [host]:[port]). The engine
  /// is built on the native thread once the handshake lands; poll [netState] for progress.
  /// [inputDelay] 0 = adaptive from measured RTT. Returns null if unsupported/compiled-out.
  static TogetherSession? startNet({
    required String romA,
    String? saveA,
    required String romB,
    String? saveB,
    required int role,
    required String host,
    required int port,
    String name = '',
    int inputDelay = 0,
    int appVersion = 1,
  }) {
    if (!(Platform.isAndroid || Platform.isLinux)) return null;
    final b = _Bind(_open());
    final a0 = romA.toNativeUtf8();
    final a1 = (saveA ?? '').toNativeUtf8();
    final b0 = romB.toNativeUtf8();
    final b1 = (saveB ?? '').toNativeUtf8();
    final hp = host.toNativeUtf8();
    final nm = name.toNativeUtf8();
    try {
      final h = b.startNet(a0, saveA == null ? nullptr : a1, b0, saveB == null ? nullptr : b1,
          role, hp, port, appVersion, nm, inputDelay);
      if (h == nullptr) return null;
      return TogetherSession._(b, h, calloc<Uint32>());
    } finally {
      malloc.free(a0); malloc.free(a1); malloc.free(b0); malloc.free(b1);
      malloc.free(hp); malloc.free(nm);
    }
  }

  /// Start a networked session over BLUETOOTH (I2.5): per-frame inputs cross a byte-ring transport
  /// fed by a connected RFCOMM socket. The caller must already have the RFCOMM socket connected
  /// (via BtLink.host/join), then: call this, read [btTransport], and BtLink.attach(that handle) to
  /// start the Kotlin pump. [role] 0 = host, 1 = guest. [inputDelay] 0 = adaptive from measured RTT.
  /// Returns null if unsupported/compiled-out or the transport couldn't be created.
  static TogetherSession? startNetBt({
    required String romA,
    String? saveA,
    required String romB,
    String? saveB,
    required int role,
    String name = '',
    int inputDelay = 0,
    int appVersion = 1,
  }) {
    if (!Platform.isAndroid) return null; // BT is Android-only
    final b = _Bind(_open());
    final a0 = romA.toNativeUtf8();
    final a1 = (saveA ?? '').toNativeUtf8();
    final b0 = romB.toNativeUtf8();
    final b1 = (saveB ?? '').toNativeUtf8();
    final nm = name.toNativeUtf8();
    try {
      final h = b.startNetBt(a0, saveA == null ? nullptr : a1, b0, saveB == null ? nullptr : b1,
          role, appVersion, nm, inputDelay);
      if (h == nullptr) return null;
      return TogetherSession._(b, h, calloc<Uint32>());
    } finally {
      malloc.free(a0); malloc.free(a1); malloc.free(b0); malloc.free(b1); malloc.free(nm);
    }
  }

  /// BT byte-ring transport handle to hand to BtLink.attach() (0 for a non-BT session).
  int get btTransport => _b.btTransport(_h);

  void setKeys(int keys) => _b.setKeys(_h, keys);
  void feedRemote(int frame, int keys) => _b.feedRemote(_h, frame, keys);
  int get headFrame => _b.head(_h);
  int get confirmedFrame => _b.confirmed(_h);
  int get rollbacks => _b.rollbacks(_h);

  /// Networked-session state: 0 connecting/handshake, 1 running, 2 rejected, 3 lost/error,
  /// 4 ROM mismatch (the partner's copy of game A or B doesn't byte-match this phone's).
  int get netState => _b.netState(_h);
  int get rttMs => _b.rttMs(_h);
  int get delay => _b.delay(_h);
  int get desyncs => _b.desyncs(_h);
  int get hashChecks => _b.hashChecks(_h);

  /// The partner's display name, once connected ("" before then / for a solo session).
  String get partnerName => _b.partnerName(_h).toDartString();

  /// The local console's latest frame as a 240x160 pixel view (zero-copy into native memory;
  /// valid until the next call). Returns null if no frame yet.
  ({int seq, Uint32List pixels})? acquireFrame() {
    final p = _b.acquire(_h, _seq);
    if (p == nullptr) return null;
    return (seq: _seq.value, pixels: p.asTypedList(_pixels));
  }

  void dispose() {
    _b.stop(_h);
    calloc.free(_seq);
  }
}
