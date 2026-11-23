// A small on-screen performance overlay: emulated FPS (target 59.73), speed as
// a % of real time, audio buffer fill + underruns, and emulation compute time
// per frame. FPS is measured from frames completed by the emulation thread over
// the sample window — not from UI frames — so it reflects true emulation speed.

import 'dart:async';

import 'package:flutter/material.dart';

import '../emulator/gba_core.dart';
import 'theme.dart';

class PerfOverlay extends StatefulWidget {
  const PerfOverlay({super.key, required this.core});

  final EmuCore core;

  @override
  State<PerfOverlay> createState() => _PerfOverlayState();
}

class _PerfOverlayState extends State<PerfOverlay> {
  Timer? _timer;
  int _lastFrames = 0;
  int _lastMicros = 0;
  PerfStats? _stats;

  static const _window = Duration(milliseconds: 500);

  @override
  void initState() {
    super.initState();
    _lastFrames = widget.core.frameCount;
    _lastMicros = DateTime.now().microsecondsSinceEpoch;
    _timer = Timer.periodic(_window, (_) => _sample());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _sample() {
    final now = DateTime.now().microsecondsSinceEpoch;
    final frames = widget.core.frameCount;
    final dt = (now - _lastMicros) / 1e6;
    final fps = dt > 0 ? (frames - _lastFrames) / dt : 0.0;
    _lastFrames = frames;
    _lastMicros = now;
    if (!mounted) return;
    setState(() => _stats = PerfStats(
          fps: fps,
          audioFill: widget.core.audioFill,
          audioRingFrames: widget.core.audioRingFrames,
          underruns: widget.core.audioUnderruns,
          frameMicros: widget.core.frameMicros,
        ));
  }

  @override
  Widget build(BuildContext context) {
    final s = _stats;
    if (s == null) return const SizedBox.shrink();
    final accent = context.c.accent;
    // Green when at/above full speed, accent when below.
    final good = s.fps >= PerfStats.targetFps - 2;
    final fpsColor = good ? const Color(0xFF3DDC84) : accent;
    TextStyle style(Color c) => TextStyle(
        fontFamily: bodyFont, fontSize: 11, fontWeight: FontWeight.w800, color: c, height: 1.4);

    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${s.fps.toStringAsFixed(1)} fps  ·  ${s.speedPercent.round()}%',
                style: style(fpsColor)),
            Text('target ${PerfStats.targetFps.toStringAsFixed(2)}',
                style: style(const Color(0xFFA3A3A3))),
            Text(
                'audio ${s.bufferPercent.round()}%  ·  ${s.underruns} ur',
                style: style(s.underruns > 0 ? accent : const Color(0xFFD4D4D4))),
            Text('cpu ${s.frameMillis.toStringAsFixed(1)} ms/frame',
                style: style(
                    s.frameMillis > 16.7 ? accent : const Color(0xFFD4D4D4))),
          ],
        ),
      ),
    );
  }
}
