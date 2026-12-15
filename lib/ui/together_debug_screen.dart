// together_debug_screen.dart — v2.2 I2.2(c) DEBUG screen.
// Runs the native Together engine (both consoles in-process, input rollback) on ONE phone in
// solo mode (idle remote) and renders the LOCAL console at full speed, to confirm the
// engine -> bridge -> FFI -> Flutter video/input path works on-device. Debug builds only
// (the engine is compiled out of release). This is a scaffold for I2.3 (real transport) +
// I2.5 (two-phone trade), not the shipping UI.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../emulator/game_library.dart';
import '../emulator/together_core.dart';
import 'video.dart';

// GBA KEYINPUT bit order (matches gba_set_keys).
const int _kA = 0x001, _kB = 0x002, _kSelect = 0x004, _kStart = 0x008;
const int _kRight = 0x010, _kLeft = 0x020, _kUp = 0x040, _kDown = 0x080, _kR = 0x100, _kL = 0x200;

class TogetherDebugScreen extends StatefulWidget {
  const TogetherDebugScreen({super.key, required this.gameA, required this.gameB});
  final GameFiles gameA;
  final GameFiles gameB;

  @override
  State<TogetherDebugScreen> createState() => _TogetherDebugScreenState();
}

class _TogetherDebugScreenState extends State<TogetherDebugScreen>
    with SingleTickerProviderStateMixin {
  TogetherSession? _session;
  Ticker? _ticker;
  ui.Image? _image;
  bool _decoding = false;
  int _lastSeq = -1;
  int _keys = 0;
  String? _error;

  // fps meter
  int _frames = 0;
  double _fps = 0;
  Duration _lastFpsAt = Duration.zero;

  @override
  void initState() {
    super.initState();
    final a = widget.gameA, b = widget.gameB;
    _session = TogetherSession.start(
      romA: a.rom.path,
      saveA: a.save.existsSync() ? a.save.path : null,
      romB: b.rom.path,
      saveB: b.save.existsSync() ? b.save.path : null,
      localPlayer: 0, // this screen drives console A (game A)
      inputDelay: 2,
      soloIdle: true, // no transport: partner sends idle input so it never stalls
    );
    if (_session == null) {
      _error = 'Together engine unavailable (release build, or ROM load failed).';
      return;
    }
    _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration now) {
    final s = _session;
    if (s == null) return;
    s.setKeys(_keys);
    final f = s.acquireFrame();
    if (f != null && f.seq != _lastSeq && !_decoding) {
      _lastSeq = f.seq;
      // copy out of the native buffer (reused next frame) before the async decode
      final bytes = Uint8List.fromList(
          f.pixels.buffer.asUint8List(f.pixels.offsetInBytes, f.pixels.lengthInBytes));
      _decoding = true;
      ui.decodeImageFromPixels(bytes, 240, 160, ui.PixelFormat.rgba8888, (img) {
        _decoding = false;
        if (!mounted) { img.dispose(); return; }
        _image?.dispose();
        setState(() => _image = img);
      });
    }
    _frames++;
    if ((now - _lastFpsAt).inMilliseconds >= 500) {
      final dt = (now - _lastFpsAt).inMicroseconds / 1e6;
      setState(() => _fps = dt > 0 ? _frames / dt : 0);
      _frames = 0;
      _lastFpsAt = now;
    }
  }

  void _press(int bit, bool down) {
    setState(() => _keys = down ? (_keys | bit) : (_keys & ~bit));
    _session?.setKeys(_keys);
  }

  Widget _btn(String label, int bit, {double size = 52}) {
    return Listener(
      onPointerDown: (_) => _press(bit, true),
      onPointerUp: (_) => _press(bit, false),
      onPointerCancel: (_) => _press(bit, false),
      child: Container(
        width: size, height: size, margin: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: (_keys & bit) != 0 ? Colors.orange : Colors.white24,
          borderRadius: BorderRadius.circular(8),
        ),
        alignment: Alignment.center,
        child: Text(label, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      ),
    );
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _session?.dispose();
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = _session;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: const Text('Together (debug)'), backgroundColor: Colors.black),
      body: _error != null
          ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!, style: const TextStyle(color: Colors.white))))
          : Column(children: [
              // video
              Expanded(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: 240 / 160,
                    child: _image == null
                        ? const ColoredBox(color: Colors.black)
                        : CustomPaint(
                            painter: GameScreenPainter(
                              image: _image!,
                              filter: VideoFilter.sharp,
                              intensity: 1.0,
                              colorCorrection: false,
                            ),
                          ),
                  ),
                ),
              ),
              // stats
              Padding(
                padding: const EdgeInsets.all(6),
                child: Text(
                  'head ${s?.headFrame ?? 0} · confirmed ${s?.confirmedFrame ?? 0} · '
                  'rollbacks ${s?.rollbacks ?? 0} · ui ${_fps.toStringAsFixed(0)} fps',
                  style: const TextStyle(color: Colors.greenAccent, fontSize: 12),
                ),
              ),
              // minimal controls
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    Column(children: [
                      _btn('↑', _kUp),
                      Row(mainAxisSize: MainAxisSize.min, children: [_btn('←', _kLeft), _btn('→', _kRight)]),
                      _btn('↓', _kDown),
                    ]),
                    Column(children: [
                      Row(mainAxisSize: MainAxisSize.min, children: [_btn('L', _kL), _btn('R', _kR)]),
                      Row(mainAxisSize: MainAxisSize.min, children: [_btn('SEL', _kSelect, size: 44), _btn('STA', _kStart, size: 44)]),
                    ]),
                    Column(children: [
                      _btn('A', _kA),
                      _btn('B', _kB),
                    ]),
                  ],
                ),
              ),
            ]),
    );
  }
}
