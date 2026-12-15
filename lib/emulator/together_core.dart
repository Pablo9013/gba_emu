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
        stop = lib.lookupFunction<_StopC, _Stop>('gba_together_session_stop'),
        setKeys = lib.lookupFunction<_SetKeysC, _SetKeys>('gba_together_session_set_keys'),
        feedRemote = lib.lookupFunction<_FeedC, _Feed>('gba_together_session_feed_remote'),
        acquire = lib.lookupFunction<_AcquireC, _Acquire>('gba_together_session_acquire_frame'),
        head = lib.lookupFunction<_U32C, _U32>('gba_together_session_head'),
        confirmed = lib.lookupFunction<_U32C, _U32>('gba_together_session_confirmed'),
        rollbacks = lib.lookupFunction<_U32C, _U32>('gba_together_session_rollbacks');
  final _Start start;
  final _Stop stop;
  final _SetKeys setKeys;
  final _Feed feedRemote;
  final _Acquire acquire;
  final _U32 head, confirmed, rollbacks;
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

  void setKeys(int keys) => _b.setKeys(_h, keys);
  void feedRemote(int frame, int keys) => _b.feedRemote(_h, frame, keys);
  int get headFrame => _b.head(_h);
  int get confirmedFrame => _b.confirmed(_h);
  int get rollbacks => _b.rollbacks(_h);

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
