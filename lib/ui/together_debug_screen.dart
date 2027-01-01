// together_debug_screen.dart — v2.2 Together ("Link together") UI. SHIPPED as of I2.5.
//
// TogetherLauncher: pick Host / Join (or Solo practice). Host/Join run a NETWORKED Together
// session — each phone runs both consoles and exchanges only per-frame inputs over the real
// Wi-Fi transport. Join offers NSD discovery plus a manual IP field (NSD/mDNS doesn't cross a
// NATed network, and some routers isolate clients — a hotspot is the fallback). Solo runs both
// consoles on one phone (idle remote) for practice / render check.
//
// TogetherDebugScreen: drives one session and renders the LOCAL console via a Ticker + painter,
// with audio. The on-screen engine counters show only in debug builds; shipping shows a short
// status line. (Class/file keep the historical "debug" name; it is the real shipping screen.)

import 'dart:async';
import 'dart:io' show File, Platform;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../emulator/game_library.dart';
import '../emulator/together_core.dart';
import '../emulator/together_save_sync.dart';
import 'bt_link.dart';
import 'gamepad.dart';
import 'gamepad_editor.dart';
import 'gamepad_layout.dart';
import 'video.dart';
import 'wifi_discovery.dart';

// Fixed port for Together debug sessions (distinct, debug-only).
const int _togetherPort = 47900;

// Fixed input delay (frames) for Bluetooth. MUST be a constant both peers share: the engine's
// per-peer ADAPTIVE delay (inputDelay<=0) each measures its own RTT and computes
// D=round(RTT/16.7)+1 — fine on Wi-Fi (RTT ~4ms → both get D=1), but on Bluetooth (median
// ~30ms, p95 ~90ms, jittery) the two phones' RTT medians can land on opposite sides of a
// rounding boundary and pick DIFFERENT D, which misaligns the input streams and desyncs
// immediately (reproduced on two real phones: Wi-Fi in-sync, BT desync-on-connect). A fixed
// shared D removes the mismatch; 4 covers BT's higher latency with few stalls, and the extra
// ~3 frames of self-latency are invisible for a menu-paced trade/battle.
const int _btInputDelay = 4;

enum TogetherMode { solo, host, join, btHost, btJoin }

bool _isBt(TogetherMode m) => m == TogetherMode.btHost || m == TogetherMode.btJoin;

// ---------------------------------------------------------------------------
// Launcher: Solo / Host / Join, reusing the Wi-Fi (NSD) discovery for Join.
// ---------------------------------------------------------------------------
class TogetherLauncher extends StatefulWidget {
  const TogetherLauncher(
      {super.key, required this.gameA, required this.gameB, this.sameGame = false});
  final GameFiles gameA;
  final GameFiles gameB;
  // sameGame: both players run the SAME one game (gameA == gameB), each with their own save.
  final bool sameGame;

  @override
  State<TogetherLauncher> createState() => _TogetherLauncherState();
}

class _TogetherLauncherState extends State<TogetherLauncher> {
  final _discovery = WifiDiscovery();
  StreamSubscription<List<DiscoveredHost>>? _sub;
  List<DiscoveredHost> _hosts = const [];
  bool _browsing = false;
  final _ipController = TextEditingController();

  BtLink? _bt;
  StreamSubscription<BtLinkEvent>? _btSub;

  String get _label =>
      widget.sameGame ? widget.gameA.name : '${widget.gameA.name} ↔ ${widget.gameB.name}';

  // Cross-version: show which game each role plays (Host = console A = first game; Join = B).
  Widget _rolePlays(String role, String game) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(children: [
          const Icon(Icons.arrow_right, size: 18, color: Colors.grey),
          Text('$role ', style: const TextStyle(fontWeight: FontWeight.w600)),
          Expanded(
              child: Text('plays $game',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.grey))),
        ]),
      );

  @override
  void dispose() {
    _sub?.cancel();
    _discovery.dispose();
    _ipController.dispose();
    _btSub?.cancel();
    _bt?.stop(); // if we navigated to the screen, _bt is already null (ownership handed over)
    super.dispose();
  }

  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  // --- Bluetooth connect (reuses the v2.0 BT connect flow, then runs a Together session) ------
  String _code() => (1000 + math.Random().nextInt(9000)).toString();

  Future<void> _btHostTap() async {
    final bt = _bt ??= BtLink();
    if (!await bt.ensurePermissions()) {
      _snack('Allow Bluetooth / Nearby devices, then tap again.');
      return;
    }
    await _btListen();
    final code = _code();
    await bt.host(code);
    if (mounted) _showHosting(code);
  }

  Future<void> _btJoinTap() async {
    final bt = _bt ??= BtLink();
    if (!await bt.ensurePermissions()) {
      _snack('Allow Bluetooth / Nearby devices, then tap again.');
      return;
    }
    if (mounted) _showBtDevices();
  }

  // Shared event handler for the connect phase (host accept / join code).
  Future<void> _btListen() async {
    await _btSub?.cancel();
    _btSub = _bt!.events().listen((e) async {
      switch (e.type) {
        case 'connected': // host: a joiner connected (our code is on screen)
          if (mounted) Navigator.of(context, rootNavigator: true).maybePop(); // close hosting dialog
          await _goBt(TogetherMode.btHost);
        case 'codeReceived': // join: confirm the code matches the host's screen
          final ok = await _confirmCode(e.code ?? '????', e.remote ?? 'the other phone');
          if (ok) {
            await _goBt(TogetherMode.btJoin);
          } else {
            await _bt?.stop();
            _bt = null;
          }
        case 'error':
          if (mounted) Navigator.of(context, rootNavigator: true).maybePop();
          _snack('Bluetooth: ${e.message ?? 'failed'}');
          await _bt?.stop();
          _bt = null;
      }
    });
  }

  // Hand the connected link to the render screen (it does save-sync + startNetBt + attach).
  Future<void> _goBt(TogetherMode mode) async {
    await _btSub?.cancel();
    _btSub = null;
    final bt = _bt;
    _bt = null; // ownership moves to the screen, which stops it on dispose
    if (bt == null || !mounted) {
      bt?.stop();
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => TogetherDebugScreen(
          gameA: widget.gameA,
          gameB: widget.gameB,
          sameGame: widget.sameGame,
          mode: mode,
          btLink: bt),
    ));
  }

  Future<bool> _confirmCode(String code, String remote) async {
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Confirm the code'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('Connected to $remote.'),
          const SizedBox(height: 8),
          const Text('Does this code match the other phone?'),
          const SizedBox(height: 12),
          Text(code,
              style: const TextStyle(
                  fontSize: 32, fontWeight: FontWeight.bold, letterSpacing: 6)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('No, cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Yes, link')),
        ],
      ),
    );
    return ok ?? false;
  }

  void _showHosting(String code) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Hosting over Bluetooth'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('On the other phone: Link together → Bluetooth → Join → pick this '
              'device, then confirm this code:'),
          const SizedBox(height: 12),
          Text(code,
              style: const TextStyle(
                  fontSize: 32, fontWeight: FontWeight.bold, letterSpacing: 6)),
          const SizedBox(height: 12),
          const Row(mainAxisSize: MainAxisSize.min, children: [
            SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            SizedBox(width: 10),
            Text('Waiting…'),
          ]),
        ]),
        actions: [
          TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                _bt?.stop();
                _bt = null;
              },
              child: const Text('Cancel')),
        ],
      ),
    );
  }

  // Bottom sheet: paired + freshly-discovered devices to join.
  void _showBtDevices() {
    final found = <String, BtDevice>{};
    StreamSubscription<BtLinkEvent>? discSub;
    var initialized = false;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        if (!initialized) {
          initialized = true;
          discSub = _bt!.events().listen((e) {
            if (e.type == 'found' && e.device != null) {
              found[e.device!.address] = e.device!;
              setSheet(() {});
            }
          });
          _bt!.paired().then((list) {
            for (final d in list) {
              found.putIfAbsent(d.address, () => d);
            }
            if (ctx.mounted) setSheet(() {});
          });
          _bt!.startDiscovery();
        }
        final devices = found.values.toList();
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text('Pick the host phone',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              if (devices.isEmpty)
                const Padding(
                    padding: EdgeInsets.all(16),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      SizedBox(width: 10),
                      Text('Searching for devices…'),
                    ]))
              else
                // Scroll the device list: paired + discovered can easily exceed the sheet height
                // (overflowed on a real phone with a few paired BT devices).
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final d in devices)
                        ListTile(
                          leading: Icon(d.paired ? Icons.bluetooth_connected : Icons.bluetooth),
                          title: Text(d.name.isEmpty ? d.address : d.name),
                          subtitle: Text(d.paired ? 'paired' : d.address),
                          onTap: () async {
                            await discSub?.cancel();
                            await _bt!.stopDiscovery();
                            if (ctx.mounted) Navigator.pop(ctx);
                            await _btListen();
                            await _bt!.join(d.address);
                          },
                        ),
                    ],
                  ),
                ),
            ]),
          ),
        );
      }),
    ).whenComplete(() {
      discSub?.cancel();
      _bt?.stopDiscovery();
    });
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
          sameGame: widget.sameGame,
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
      appBar: AppBar(title: const Text('Link together')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(_label, style: const TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          Text(
              widget.sameGame
                  ? 'Both phones run ${widget.gameA.name}. One player hosts, the other joins — '
                      'each keeps their own save.'
                  : 'Both phones need both games. Your role decides which game you play:',
              style: const TextStyle(fontSize: 12, color: Colors.grey)),
          if (!widget.sameGame) ...[
            const SizedBox(height: 8),
            _rolePlays('Host', widget.gameA.name),
            _rolePlays('Join', widget.gameB.name),
          ],
          const SizedBox(height: 20),
          const Text('Wi-Fi', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 2),
          const Text(
              'Tip: if Join can’t find the host, use one phone’s Wi-Fi hotspot (some routers '
              'block phone-to-phone connections).',
              style: TextStyle(fontSize: 11, color: Colors.grey)),
          const SizedBox(height: 8),
          FilledButton(
              onPressed: () => _open(TogetherMode.host),
              child: const Text('Host over Wi-Fi')),
          const SizedBox(height: 8),
          OutlinedButton(
              onPressed: _browsing ? null : _startBrowsing,
              child: Text(_browsing ? 'Searching for hosts…' : 'Join over Wi-Fi')),
          if (Platform.isAndroid) ...[
            const SizedBox(height: 18),
            const Text('Bluetooth', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 2),
            const Text('No Wi-Fi needed — pair the two phones in Android settings first for '
                'the smoothest connect.',
                style: TextStyle(fontSize: 11, color: Colors.grey)),
            const SizedBox(height: 8),
            FilledButton.tonal(
                onPressed: _btHostTap, child: const Text('Host over Bluetooth')),
            const SizedBox(height: 8),
            OutlinedButton(
                onPressed: _btJoinTap, child: const Text('Join over Bluetooth')),
          ],
          const SizedBox(height: 14),
          // (The engine's solo mode — TogetherMode.solo / _startSolo — is kept for tests, but the
          // menu entry was removed: with no partner the second console just idles, so there's
          // nothing to actually practice against.)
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
          if (_browsing && _hosts.isEmpty)
            const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                    'No hosts found yet…\nMake sure the other phone tapped Host and '
                    'both are on the same Wi-Fi. If it still doesn’t appear, try one '
                    'phone’s hotspot and type its IP below.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.grey))),
          if (_browsing)
            for (final h in _hosts)
              ListTile(
                leading: const Icon(Icons.wifi),
                title: Text(h.name),
                subtitle: Text('${h.host}:${h.port}'),
                onTap: () => _open(TogetherMode.join, host: h.host, port: h.port),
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
    this.btLink,
    this.sameGame = false,
  });
  final GameFiles gameA;
  final GameFiles gameB;
  final TogetherMode mode;
  final String? host; // for join
  final int port;
  final BtLink? btLink; // for btHost/btJoin: the already-connected RFCOMM link
  final bool sameGame; // both players run the same one game (gameA); gameB is ignored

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
  int _lastNetState = -1; // rebuild the UI when the link state changes (drop/desync/connect)
  String? _hostIp; // this device's LAN IP, shown on the host wait screen for manual-join fallback

  // On-screen gamepad layout/skin — the same one single-player uses.
  final LayoutRepository _layoutRepo = LayoutRepository(FileLayoutStore());
  LayoutSettings? _layout;
  bool _editing = false; // showing the button-layout editor over the running session

  bool get _networked => widget.mode != TogetherMode.solo;
  bool get _host =>
      widget.mode == TogetherMode.host || widget.mode == TogetherMode.btHost ||
      widget.mode == TogetherMode.solo; // solo drives console A like a host

  // ROM for each console (0 = A, 1 = B). Same-game uses the one ROM for both slots.
  String get _romA => widget.gameA.rom.path;
  String get _romB => widget.sameGame ? widget.gameA.rom.path : widget.gameB.rom.path;

  // Save file for each console. Each player DRIVES exactly one console (host/solo → A, join → B),
  // and only that console's save is really theirs. The OTHER console belongs to the partner: it's
  // filled by save-sync from the friend's authoritative copy, so it must NOT be written into our own
  // real save for that game — otherwise joining would clobber our own progress in the game we're not
  // driving (bug: the joiner's real FireRed save was overwritten by the host's at connect, so it
  // looked like the .sav never loaded). So the non-driven console reads/writes a throwaway
  // "<save>.partner" replica instead of the real file. This applies to BOTH same-game (one ROM, two
  // saves) and cross-version (two ROMs). Solo owns both consoles, so it uses the real saves.
  File _consoleSave(int console) {
    final real = widget.sameGame
        ? widget.gameA.save
        : (console == 0 ? widget.gameA.save : widget.gameB.save);
    if (!_networked) return real; // solo: one phone owns both consoles
    final drivesThis = (console == 0) == _host; // host/solo drive A, join drives B
    return drivesThis ? real : File('${real.path}.partner');
  }

  @override
  void initState() {
    super.initState();
    _layoutRepo.load().then((l) {
      if (mounted) setState(() => _layout = l);
    });
    if (widget.mode == TogetherMode.host) {
      // Show the host's own LAN IP while it waits, so a joiner whose Wi-Fi can't auto-discover
      // (router filtering mDNS/broadcast) can type it into "Join IP" instead.
      localWifiIp().then((ip) {
        if (mounted && ip != null) setState(() => _hostIp = ip);
      });
    }
    if (widget.mode == TogetherMode.solo) {
      _startSolo();
    } else if (_isBt(widget.mode)) {
      // Bluetooth: save-sync + session over the already-connected RFCOMM socket.
      setState(() => _syncingSaves = true);
      _btSyncThenStart();
    } else {
      // Networked (Wi-Fi): sync each console's CURRENT save with the partner BEFORE the engine
      // starts. Together replicate-simulates BOTH consoles on both devices, so mismatched
      // starting save data for either console is a real desync source the I2.4 ROM-match
      // check can't catch (that only hashes the immutable ROM file). See
      // together_save_sync.dart / docs §17 I2.5 (found on a real two-device run).
      setState(() => _syncingSaves = true);
      _syncThenStartNet();
    }
  }

  // Bluetooth: the RFCOMM socket is already connected (launcher did host/join + code). Sync saves
  // over it, start the BT session, then attach the Kotlin pump to the native byte-ring transport.
  Future<void> _btSyncThenStart() async {
    final bt = widget.btLink;
    if (bt == null) {
      setState(() { _syncingSaves = false; _error = 'Bluetooth link missing.'; });
      return;
    }
    final host = widget.mode == TogetherMode.btHost;
    final sa = _consoleSave(0), sb = _consoleSave(1);
    try {
      // Pass the paths unconditionally (not existsSync-gated): the RECEIVING side needs a valid
      // path to write the partner's save into even when the target (e.g. a fresh ".partner" slot)
      // doesn't exist yet. The send side handles a missing file as a zero-length save, and a
      // zero-length receive deletes the local copy — so "start fresh" still propagates correctly.
      await bt.exchangeSaves(isHost: host, saveA: sa.path, saveB: sb.path);
    } catch (e) {
      if (!mounted) return;
      setState(() { _syncingSaves = false; _error = 'Could not sync saves over Bluetooth: $e'; });
      return;
    }
    if (!mounted) return;
    // Re-read save paths (the exchange may have replaced one with the partner's current save).
    final saveA = sa.existsSync() ? sa.path : null;
    final saveB = sb.existsSync() ? sb.path : null;
    final s = TogetherSession.startNetBt(
        romA: _romA, saveA: saveA, romB: _romB, saveB: saveB,
        role: host ? 0 : 1, name: host ? 'host' : 'join', inputDelay: _btInputDelay);
    if (s == null) {
      setState(() { _syncingSaves = false; _error = 'Together engine unavailable.'; });
      return;
    }
    await bt.attach(s.btTransport); // start pumping the socket <-> the input stream
    if (!mounted) { s.dispose(); return; }
    _session = s;
    setState(() => _syncingSaves = false);
    _ticker = createTicker(_onTick)..start();
  }

  void _startSolo() {
    final sa = _consoleSave(0), sb = _consoleSave(1);
    _session = TogetherSession.start(
      romA: _romA,
      saveA: sa.existsSync() ? sa.path : null,
      romB: _romB,
      saveB: sb.existsSync() ? sb.path : null,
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
    final sa = _consoleSave(0), sb = _consoleSave(1);
    try {
      if (widget.mode == TogetherMode.host) {
        await hostExchangeSaves(port: widget.port + 1, saveA: sa, saveB: sb);
      } else {
        await joinExchangeSaves(
            host: widget.host ?? '127.0.0.1',
            port: widget.port + 1,
            saveA: sa,
            saveB: sb);
      }
    } catch (e) {
      if (!mounted) return;
      // A failure here is almost always the two phones not being able to reach each other over
      // Wi-Fi — usually the router isolating its clients (guest / ISP Wi-Fi), which no app can work
      // around. Show the two paths that DO work instead of a raw socket exception.
      final msg = widget.mode == TogetherMode.host
          ? 'Your friend couldn’t connect over Wi-Fi. This network may block phone-to-phone '
              'connections. Try Bluetooth instead, or turn on this phone’s Wi-Fi hotspot and have '
              'your friend join it.'
          : 'Couldn’t reach the host over Wi-Fi. This network may block phone-to-phone '
              'connections. Try Bluetooth instead, or have one phone turn on its Wi-Fi hotspot '
              'and join that.';
      setState(() {
        _syncingSaves = false;
        _error = msg;
      });
      return;
    }
    if (!mounted) return;
    // Re-read the save paths now — the exchange above may have just overwritten one of them
    // with the partner's current save, so both devices start this console from the same state.
    final saveA = sa.existsSync() ? sa.path : null;
    final saveB = sb.existsSync() ? sb.path : null;
    _session = widget.mode == TogetherMode.host
        ? TogetherSession.startNet(
            romA: _romA,
            saveA: saveA,
            romB: _romB,
            saveB: saveB,
            role: 0,
            host: '0.0.0.0',
            port: widget.port,
            name: 'host',
            inputDelay: 0)
        : TogetherSession.startNet(
            romA: _romA,
            saveA: saveA,
            romB: _romB,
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
    // The engine stops producing frames when the link drops/stalls, so a netState change (drop,
    // desync, connect→running) wouldn't repaint on its own. Poll it each vsync and rebuild on a
    // change so the error/Reconnect screen (and the connect→game transition) always shows.
    if (s.netState != _lastNetState) {
      _lastNetState = s.netState;
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    _ticker?.dispose();
    // BT: stop the Kotlin pump (joins its reader/writer threads) BEFORE the native session frees
    // the byte-ring transport, so the pump never touches freed memory.
    widget.btLink?.stop();
    _session?.dispose();
    _image?.dispose();
    super.dispose();
  }

  // Human-readable connection line for the overlay.
  String _netLine(TogetherSession s) {
    switch (s.netState) {
      case 0:
        if (widget.mode == TogetherMode.host) {
          return _hostIp == null
              ? 'waiting for a peer to join…'
              : 'waiting for a peer to join…\n\nIf your friend can’t find you, have them tap '
                  '“Join IP” and type:\n$_hostIp';
        }
        return 'connecting…';
      case 2:
        return 'rejected (role/version mismatch)';
      case 3:
        if (_isBt(widget.mode)) {
          return widget.mode == TogetherMode.btHost
              ? 'link lost. Tap Reconnect, then Host over Bluetooth again and have your friend re-join.'
              : 'link lost. Tap Reconnect, then Join over Bluetooth and reconnect to the host.';
        }
        return widget.mode == TogetherMode.host
            ? 'link lost. Tap Reconnect, then host again and have your friend re-join.'
            : 'link lost. Tap Reconnect, then pick the host again once they re-host.';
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
    // Full-screen like single-player: the local console fills the screen with the same on-screen
    // gamepad overlaid. Setup/connection states show a centered message instead of the game.
    Widget? overlay;
    if (_error != null) {
      overlay = _centerMsg(_error!, icon: Icons.error_outline);
    } else if (_syncingSaves) {
      overlay = _centerBusy('syncing saves with partner…', cancellable: true);
    } else if (_layout == null) {
      overlay = _centerBusy('loading…');
    } else if (_networked && s != null && s.netState == 0) {
      overlay = _centerBusy(_netLine(s), cancellable: true);
    } else if (_networked && s != null && s.netState >= 2) {
      // Reconnect is offered on a recoverable drop — lost (3) or desync (5), not a config error
      // (rejected/ROM-mismatch). It returns to the Link-together screen to re-establish fresh;
      // works for both Wi-Fi (re-host / re-pick) and Bluetooth (re-pair / re-join).
      final canReconnect = s.netState == 3 || s.netState == 5;
      overlay = _centerMsg(_netLine(s),
          icon: Icons.link_off, onReconnect: canReconnect ? _reconnect : null);
    }
    return PopScope(
      canPop: !_editing, // back exits the editor first, not the session
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _editing) setState(() => _editing = false);
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: overlay != null ? SafeArea(child: overlay) : _play(context, _layout!),
      ),
    );
  }

  void _commitLayout(Orientation o, GamepadLayout layout, double opacity) {
    final settings = _layout;
    if (settings == null) return;
    settings.setCustom(o, layout);
    settings.opacity = opacity;
    _layoutRepo.save(settings);
    setState(() => _editing = false);
  }

  void _resetLayout(Orientation o) {
    final settings = _layout;
    if (settings == null) return;
    settings.resetToAuto(o);
    _layoutRepo.save(settings);
    setState(() => _editing = false);
  }

  // Wi-Fi only (for now): after a drop/desync, re-establish by returning to the Link-together
  // screen rather than auto-reconnecting to the cached host:port. An immediate reconnect to the
  // same fixed port right after a teardown lands a half-stalled TCP connection on some APs (seen
  // on-device: the host→joiner direction just retransmits, so the joiner never completes the
  // handshake). A fresh connect — host re-hosts, joiner re-picks it from live discovery — gets a
  // new socket/path and reliably works. Popping this session triggers dispose(), which writes
  // back each player's own save (a clean loss) or leaves it untouched (a desync).
  void _reconnect() => Navigator.of(context).maybePop();

  // Game + the standard on-screen gamepad, laid out exactly like the single-player screen.
  Widget _play(BuildContext context, LayoutSettings settings) {
    final mq = MediaQuery.of(context);
    final available = mq.size;
    final orientation = mq.orientation;
    final vp = mq.viewPadding;
    final gi = mq.systemGestureInsets;
    final safe = EdgeInsets.fromLTRB(
      math.max(vp.left, gi.left), math.max(vp.top, gi.top),
      math.max(vp.right, gi.right), math.max(vp.bottom, gi.bottom));
    final game = GamepadLayout.gameRect(
        available, safe, orientation, GamepadLayout.gbaAspect);
    final drawRect = videoDrawRect(game, mq.devicePixelRatio, settings.videoScaling);
    final layout = settings.resolve(
        orientation, available, safe, GamepadLayout.gbaAspect);
    return Stack(children: [
      Positioned.fromRect(
        rect: drawRect,
        child: _image == null
            ? const ColoredBox(color: Colors.black)
            : CustomPaint(
                size: Size.infinite,
                painter: GameScreenPainter(
                  image: _image!,
                  filter: settings.videoFilter,
                  intensity: settings.filterIntensity,
                  colorCorrection: settings.colorCorrection,
                )),
      ),
      Positioned.fill(
        child: _editing
            ? GamepadEditor(
                layout: layout,
                opacity: settings.opacity,
                landscape: orientation == Orientation.landscape,
                onCommit: (l, op) => _commitLayout(orientation, l, op),
                onReset: () => _resetLayout(orientation),
              )
            : GbaGamepad(
                layout: layout,
                opacity: settings.opacity,
                haptics: settings.haptics,
                gameRect: game,
                onKeysChanged: (mask) {
                  _keys = mask;
                  _session?.setKeys(mask);
                },
                // Fast-forward would break lockstep with the partner; the menu lets you leave/edit.
                onFastForward: () => ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Fast-forward is off while linked'))),
                onMenu: _openMenu,
              ),
      ),
    ]);
  }

  Widget _centerBusy(String msg, {bool cancellable = false}) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(msg,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70)),
          // A connect/sync can take a few seconds or (on a flaky path) stall before the
          // native deadline trips — always leave a way out so the spinner is never a trap.
          if (cancellable) ...[
            const SizedBox(height: 20),
            TextButton(
                onPressed: () => Navigator.of(context).maybePop(),
                child: const Text('Back')),
          ],
        ]),
      );

  Widget _centerMsg(String msg, {required IconData icon, VoidCallback? onReconnect}) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, color: Colors.redAccent, size: 40),
            const SizedBox(height: 16),
            Text(msg,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 20),
            // On a recoverable drop, Reconnect routes back to the Link-together screen, so a
            // separate Back would land in the same place — show just the one clear action. Config
            // errors (no onReconnect) only get Back.
            onReconnect != null
                ? FilledButton.icon(
                    onPressed: onReconnect,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Reconnect'))
                : TextButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: const Text('Back')),
          ]),
        ),
      );

  void _openMenu() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.gamepad_outlined),
            title: const Text('Customize buttons'),
            onTap: () {
              Navigator.pop(ctx);
              setState(() => _editing = true);
            },
          ),
          ListTile(
            leading: const Icon(Icons.link_off),
            title: const Text('Leave'),
            onTap: () {
              Navigator.pop(ctx);
              Navigator.of(context).maybePop();
            },
          ),
        ]),
      ),
    );
  }
}
