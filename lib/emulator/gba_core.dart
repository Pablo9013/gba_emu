// Dart wrapper over native/gba_bridge.h via dart:ffi.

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

final class _GbaEmu extends Opaque {}

typedef _CreateC = Pointer<_GbaEmu> Function();
typedef _VoidEmuC = Void Function(Pointer<_GbaEmu>);
typedef _VoidEmu = void Function(Pointer<_GbaEmu>);
typedef _PathC = Int32 Function(Pointer<_GbaEmu>, Pointer<Utf8>);
typedef _Path = int Function(Pointer<_GbaEmu>, Pointer<Utf8>);
typedef _FramebufferC = Pointer<Uint32> Function(Pointer<_GbaEmu>);
typedef _SetKeysC = Void Function(Pointer<_GbaEmu>, Uint32);
typedef _SetKeys = void Function(Pointer<_GbaEmu>, int);
typedef _IntEmuC = Int32 Function(Pointer<_GbaEmu>);
typedef _IntEmu = int Function(Pointer<_GbaEmu>);
typedef _ReadAudioC = Size Function(Pointer<_GbaEmu>, Pointer<Int16>, Size);
typedef _ReadAudio = int Function(Pointer<_GbaEmu>, Pointer<Int16>, int);
typedef _TitleC = Pointer<Utf8> Function(Pointer<_GbaEmu>);
typedef _FrameCountC = Uint32 Function(Pointer<_GbaEmu>);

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
        reset = lib.lookupFunction<_VoidEmuC, _VoidEmu>('gba_reset'),
        runFrame = lib.lookupFunction<_VoidEmuC, _VoidEmu>('gba_run_frame'),
        framebuffer = lib.lookupFunction<_FramebufferC, _FramebufferC>('gba_framebuffer'),
        setKeys = lib.lookupFunction<_SetKeysC, _SetKeys>('gba_set_keys'),
        audioSampleRate = lib.lookupFunction<_IntEmuC, _IntEmu>('gba_audio_sample_rate'),
        readAudio = lib.lookupFunction<_ReadAudioC, _ReadAudio>('gba_read_audio'),
        saveState = lib.lookupFunction<_PathC, _Path>('gba_save_state'),
        loadState = lib.lookupFunction<_PathC, _Path>('gba_load_state'),
        gameTitle = lib.lookupFunction<_TitleC, _TitleC>('gba_game_title'),
        frameCount = lib.lookupFunction<_FrameCountC, _IntEmu>('gba_frame_count');

  final _CreateC create;
  final _VoidEmu destroy;
  final _Path loadRom;
  final _Path loadSave;
  final _Path loadBios;
  final _VoidEmu reset;
  final _VoidEmu runFrame;
  final _FramebufferC framebuffer;
  final _SetKeys setKeys;
  final _IntEmu audioSampleRate;
  final _ReadAudio readAudio;
  final _Path saveState;
  final _Path loadState;
  final _TitleC gameTitle;
  final _IntEmu frameCount;
}

final _Bindings _bindings = _Bindings(_openBridge());

/// One emulated Game Boy Advance. Call [dispose] when done.
class GbaCore {
  GbaCore() : _emu = _bindings.create() {
    if (_emu == nullptr) {
      throw StateError('gba_create failed');
    }
    _pixels = _bindings
        .framebuffer(_emu)
        .cast<Uint8>()
        .asTypedList(screenWidth * screenHeight * 4);
  }

  static const screenWidth = 240;
  static const screenHeight = 160;

  /// GBA refresh rate: 16.78 MHz / 280,896 cycles per frame.
  static const framesPerSecond = 59.7275;

  final Pointer<_GbaEmu> _emu;
  late final Uint8List _pixels;
  bool _disposed = false;

  /// Live RGBA8888 view of the screen. It changes on every [runFrame];
  /// copy it before handing it to anything asynchronous.
  Uint8List get pixels => _pixels;

  bool loadRom(String path) => _withPath(path, _bindings.loadRom);
  bool loadSave(String path) => _withPath(path, _bindings.loadSave);
  bool loadBios(String path) => _withPath(path, _bindings.loadBios);
  bool saveState(String path) => _withPath(path, _bindings.saveState);
  bool loadState(String path) => _withPath(path, _bindings.loadState);

  void reset() => _bindings.reset(_check());
  void runFrame() => _bindings.runFrame(_check());
  void setKeys(int buttons) => _bindings.setKeys(_check(), buttons);

  String get title => _bindings.gameTitle(_check()).toDartString();
  int get frameCount => _bindings.frameCount(_check());
  int get audioSampleRate => _bindings.audioSampleRate(_check());

  /// Drains up to [maxFrames] stereo frames of audio (interleaved L/R int16).
  Int16List readAudio(int maxFrames) {
    final buffer = calloc<Int16>(maxFrames * 2);
    try {
      final got = _bindings.readAudio(_check(), buffer, maxFrames);
      return Int16List.fromList(buffer.asTypedList(got * 2));
    } finally {
      calloc.free(buffer);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _bindings.destroy(_emu);
  }

  Pointer<_GbaEmu> _check() {
    if (_disposed) throw StateError('GbaCore used after dispose');
    return _emu;
  }

  bool _withPath(String path, _Path fn) {
    final native = path.toNativeUtf8();
    try {
      return fn(_check(), native) == 1;
    } finally {
      malloc.free(native); // toNativeUtf8 allocates with malloc
    }
  }
}
