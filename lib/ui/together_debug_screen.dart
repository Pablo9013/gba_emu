// together_debug_screen.dart — v2.2 I2.2(c)/I2.3b DEBUG screens.
//
// TogetherLauncher: pick Solo / Host / Join. Solo runs both consoles in-process (idle remote)
// to confirm the render path (I2.2c). Host/Join run a NETWORKED Together session — each phone
// runs both consoles and exchanges only per-frame inputs over the real Wi-Fi transport (I2.3).
// Join offers the existing NSD discovery list plus a manual IP field (NSD/mDNS doesn't cross
// a NATed virtual network, e.g. a PC Android emulator's virtual adapter).
//
// TogetherDebugScreen: drives one session and renders the LOCAL console via a Ticker + painter.
// Debug builds only (the engine is compiled out of release). Not the shipping UI (I2.4).

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../emulator/game_library.dart';
import '../emulator/together_core.dart';
import '../emulator/together_save_sync.dart';
import 'video.dart';
import 'wifi_discovery.dart';

// GBA KEYINPUT bit order (matches gba_set_keys).
const int _kA = 0x001, _kB = 0x002, _kSelect = 0x004, _kStart = 0x008;
const int _kRight = 0x010,
    _kLeft = 0x020,
    _kUp = 0x040,
    _kDown = 0x080,
    _kR = 0x100,
    _kL = 0x200;

// Fixed port for Together debug sessions (distinct, debug-only).
const int _togetherPort = 47900;

enum TogetherMode { solo, host, join }

// ---------------------------------------------------------------------------
// Launcher: Solo / Host / Join, reusing the Wi-Fi (NSD) discovery for Join.
// ---------------------------------------------------------------------------
class TogetherLauncher extends StatefulWidget {
  const TogetherLauncher({super.key, required this.gameA, required this.gameB});
  final GameFiles gameA;
  final GameFiles gameB;

  @override
  State<TogetherLauncher> createState() => _TogetherLauncherState();
}

class _TogetherLauncherState extends State<TogetherLauncher> {
  final _discovery = WifiDiscovery();
  StreamSubscription<List<DiscoveredHost>>? _sub;
  List<DiscoveredHost> _hosts = const [];
  bool _browsing = false;
  final _ipController = TextEditingController();

  String get _label => '${widget.gameA.name} ↔ ${widget.gameB.name}';

  @override
  void dispose() {
    _sub?.cancel();
    _discovery.dispose();
    _ipController.dispose();
    super.dispose();
  }

  Future<void> _open(TogetherMode mode,
      {String? host, int port = _togetherPort}) async {
    // Host advertises so a joiner can find it; the render screen keeps running while we wait.
    if (mode == TogetherMode.host) {
      await _discovery.advertise(name: 'Together: $_label', port: port);
    }
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => TogetherDebugScreen(
          gameA: widget.gameA,
          gameB: widget.gameB,
          mode: mode,
          host: host,
          port: port),
    ));
    if (mode == TogetherMode.host) await _discovery.stopAdvertise();
  }

  void _startBrowsing() {
    setState(() => _browsing = true);
    _sub = _discovery.discover().listen((list) {
      if (mounted) setState(() => _hosts = list);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Together (debug)')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(_label, style: const TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          const Text(
              'Both phones must pick the SAME two games. Host runs console A '
              '(first game); Join runs console B (second game).',
              style: TextStyle(fontSize: 12, color: Colors.grey)),
          const SizedBox(height: 20),
          FilledButton(
              onPressed: () => _open(TogetherMode.solo),
              child: const Text('Solo (this phone only)')),
          const SizedBox(height: 10),
          FilledButton(
              onPressed: () => _open(TogetherMode.host),
              child: const Text('Host over Wi-Fi')),
          const SizedBox(height: 10),
          OutlinedButton(
              onPressed: _browsing ? null : _startBrowsing,
              child:
                  Text(_browsing ? 'Searching for hosts…' : 'Join over Wi-Fi')),
          const SizedBox(height: 10),
          // Manual fallback: NSD/mDNS discovery doesn't cross a NATed virtual network
          // (e.g. an Android emulator's virtual adapter), so a joiner there needs to type
          // the host's LAN IP directly.
          Row(children: [
            Expanded(
              child: TextField(
                controller: _ipController,
                decoration: const InputDecoration(
                  isDense: true,
                  border: OutlineInputBorder(),
                  hintText: 'Host IP (e.g. 192.168.1.23)',
                ),
                keyboardType: TextInputType.text,
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonal(
              onPressed: () {
                final ip = _ipController.text.trim();
                if (ip.isNotEmpty) _open(TogetherMode.join, host: ip);
              },
              child: const Text('Join IP'),
            ),
          ]),
          const SizedBox(height: 12),
          if (_browsing)
            Expanded(
              child: _hosts.isEmpty
                  ? const Center(
                      child: Text('No hosts yet…',
                          style: TextStyle(color: Colors.grey)))
                  : ListView(children: [
                      for (final h in _hosts)
                        ListTile(
                          leading: const Icon(Icons.wifi),
                          title: Text(h.name),
                          subtitle: Text('${h.host}:${h.port}'),
                          onTap: () => _open(TogetherMode.join,
                              host: h.host, port: h.port),
                        ),
                    ]),
            ),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Render screen: drive one session (solo or networked) and show the local console.
// ---------------------------------------------------------------------------
class TogetherDebugScreen extends StatefulWidget {
  const TogetherDebugScreen({
    super.key,
    required this.gameA,
    required this.gameB,
    this.mode = TogetherMode.solo,
    this.host,
    this.port = _togetherPort,
  });
  final GameFiles gameA;
  final GameFiles gameB;
  final TogetherMode mode;
  final String? host; // for join
  final int port;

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
  bool _syncingSaves = false;

  // fps meter
  int _frames = 0;
  double _fps = 0;
  Duration _lastFpsAt = Duration.zero;

  bool get _networked => widget.mode != TogetherMode.solo;

  @override
  void initState() {
    super.initState();
    if (widget.mode == TogetherMode.solo) {
      _startSolo();
    } else {
      // Networked: sync each console's CURRENT save with the partner BEFORE the engine
      // starts. Together replicate-simulates BOTH consoles on both devices, so mismatched
      // starting save data for either console is a real desync source the I2.4 ROM-match
      // check can't catch (that only hashes the immutable ROM file). See
      // together_save_sync.dart / docs §17 I2.5 (found on a real two-device run).
      setState(() => _syncingSaves = true);
      _syncThenStartNet();
    }
  }

  void _startSolo() {
    final a = widget.gameA, b = widget.gameB;
    _session = TogetherSession.start(
      romA: a.rom.path,
      saveA: a.save.existsSync() ? a.save.path : null,
      romB: b.rom.path,
      saveB: b.save.existsSync() ? b.save.path : null,
      localPlayer: 0,
      inputDelay: 2,
      soloIdle: true,
    );
    if (_session == null) {
      _error =
          'Together engine unavailable (release build, or ROM load failed).';
      return;
    }
    _ticker = createTicker(_onTick)..start();
  }

  Future<void> _syncThenStartNet() async {
    final a = widget.gameA, b = widget.gameB;
    try {
      if (widget.mode == TogetherMode.host) {
        await hostExchangeSaves(
            port: widget.port + 1, saveA: a.save, saveB: b.save);
      } else {
        await joinExchangeSaves(
            host: widget.host ?? '127.0.0.1',
            port: widget.port + 1,
            saveA: a.save,
            saveB: b.save);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _syncingSaves = false;
        _error = 'Could not sync saves with the partner before starting: $e';
      });
      return;
    }
    if (!mounted) return;
    // Re-read the save paths now — the exchange above may have just overwritten one of them
    // with the partner's current save, so both devices start this console from the same state.
    final saveA = a.save.existsSync() ? a.save.path : null;
    final saveB = b.save.existsSync() ? b.save.path : null;
    _session = widget.mode == TogetherMode.host
        ? TogetherSession.startNet(
            romA: a.rom.path,
            saveA: saveA,
            romB: b.rom.path,
            saveB: saveB,
            role: 0,
            host: '0.0.0.0',
            port: widget.port,
            name: 'host',
            inputDelay: 0)
        : TogetherSession.startNet(
            romA: a.rom.path,
            saveA: saveA,
            romB: b.rom.path,
            saveB: saveB,
            role: 1,
            host: widget.host ?? '127.0.0.1',
            port: widget.port,
            name: 'join',
            inputDelay: 0);
    setState(() {
      _syncingSaves = false;
      if (_session == null) {
        _error =
            'Together engine unavailable (release build, or ROM load failed).';
      }
    });
    if (_session != null) _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration now) {
    final s = _session;
    if (s == null) return;
    s.setKeys(_keys);
    final f = s.acquireFrame();
    if (f != null && f.seq != _lastSeq && !_decoding) {
      _lastSeq = f.seq;
      final bytes = Uint8List.fromList(f.pixels.buffer
          .asUint8List(f.pixels.offsetInBytes, f.pixels.lengthInBytes));
      _decoding = true;
      ui.decodeImageFromPixels(bytes, 240, 160, ui.PixelFormat.rgba8888, (img) {
        _decoding = false;
        if (!mounted) {
          img.dispose();
          return;
        }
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
        width: size,
        height: size,
        margin: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: (_keys & bit) != 0 ? Colors.orange : Colors.white24,
          borderRadius: BorderRadius.circular(8),
        ),
        alignment: Alignment.center,
        child: Text(label,
            style: const TextStyle(
                color: Colors.white, fontWeight: FontWeight.bold)),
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

  // Human-readable connection line for the overlay.
  String _netLine(TogetherSession s) {
    switch (s.netState) {
      case 0:
        return widget.mode == TogetherMode.host
            ? 'waiting for a peer to join…'
            : 'connecting…';
      case 2:
        return 'rejected (role/version mismatch)';
      case 3:
        return 'disconnected';
      case 4:
        return "ROM mismatch — your partner's copy of one of these games doesn't match yours. "
            'Both phones need the exact same ROM files.';
      case 5:
        return 'Desync detected — this session has diverged from your partner and was stopped '
            'to avoid saving bad progress. Your save was NOT changed. Please reconnect and try again.';
      default:
        final who = s.partnerName;
        return '${who.isEmpty ? "linked" : "linked with $who"} · RTT ${s.rttMs}ms · D=${s.delay} · '
            'checks ${s.hashChecks} · ${s.desyncs == 0 ? "in sync" : "DESYNC ${s.desyncs}"}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _session;
    final connecting = _networked && s != null && s.netState == 0;
    final netErrored = _networked && s != null && s.netState >= 2;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
          title: const Text('Together (debug)'), backgroundColor: Colors.black),
      body: _error != null
          ? Center(
              child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(_error!,
                      style: const TextStyle(color: Colors.white))))
          : _syncingSaves
              ? const Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('syncing saves with partner…',
                        style: TextStyle(color: Colors.white70)),
                  ]),
                )
              : Column(children: [
                  Expanded(
                    child: Center(
                      child: connecting
                          ? Column(mainAxisSize: MainAxisSize.min, children: [
                              const CircularProgressIndicator(),
                              const SizedBox(height: 16),
                              Text(_netLine(s),
                                  style:
                                      const TextStyle(color: Colors.white70)),
                            ])
                          : netErrored
                              ? Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(Icons.link_off,
                                            color: Colors.redAccent, size: 40),
                                        const SizedBox(height: 16),
                                        Text(_netLine(s),
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(
                                                color: Colors.white70)),
                                      ]),
                                )
                              : AspectRatio(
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
                  Padding(
                    padding: const EdgeInsets.all(6),
                    child: Text(
                      'head ${s?.headFrame ?? 0} · confirmed ${s?.confirmedFrame ?? 0} · '
                      'rollbacks ${s?.rollbacks ?? 0} · ui ${_fps.toStringAsFixed(0)} fps'
                      '${_networked && s != null ? "\n${_netLine(s)}" : ""}',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: (_networked && s != null && s.desyncs > 0)
                              ? Colors.redAccent
                              : Colors.greenAccent,
                          fontSize: 12),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        Column(children: [
                          _btn('↑', _kUp),
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            _btn('←', _kLeft),
                            _btn('→', _kRight)
                          ]),
                          _btn('↓', _kDown),
                        ]),
                        Column(children: [
                          Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [_btn('L', _kL), _btn('R', _kR)]),
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            _btn('SEL', _kSelect, size: 44),
                            _btn('STA', _kStart, size: 44)
                          ]),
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
