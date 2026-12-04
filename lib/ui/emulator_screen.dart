// Runs one game. The emulation + audio run on a native thread inside the
// bridge (see native/gba_bridge.c); this screen is display-only: a Ticker pulls
// the newest finished frame once per vsync, renders it, and polls the bridge
// for state-save/load results. Input and commands go straight to the thread.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../emulator/cheats.dart';
import '../emulator/game_library.dart';
import '../emulator/game_session.dart';
import '../emulator/gba_core.dart';
import '../input/cartridge_sensors.dart';
import '../input/controller_mappings.dart';
import '../input/gamepad_channel.dart';
import '../input/input_router.dart';
import 'cheats_screen.dart';
import 'gamepad.dart';
import 'gamepad_editor.dart';
import 'gamepad_layout.dart';
import 'perf_overlay.dart';
import 'state_slots_sheet.dart';
import 'video.dart';
import 'wifi_lock.dart';
import 'wifi_discovery.dart';
import '../emulator/save_backup.dart';

class EmulatorScreen extends StatefulWidget {
  const EmulatorScreen({
    super.key,
    required this.game,
    this.resume = false,
    this.coreFactory = GbaCore.new,
    this.hardware,
  });

  final GameFiles game;

  /// Load the auto-save slot right after starting (library "Resume").
  final bool resume;

  /// Builds the emulation core. Defaults to the real native-backed [GbaCore];
  /// tests inject a fake so the screen can run without `libgbabridge`.
  final EmuCore Function() coreFactory;

  /// The game's cartridge hardware. Defaults to looking it up from the game code
  /// via the native override DB; tests pass it in (that lookup needs the bridge).
  final CartridgeHardware? hardware;

  @override
  State<EmulatorScreen> createState() => _EmulatorScreenState();
}

/// Fast-forward speeds: 2x/3x/4x throttled, plus unthrottled "max".
enum FfSpeed {
  x2(2.0, '2×'),
  x3(3.0, '3×'),
  x4(4.0, '4×'),
  max(0.0, 'MAX');

  const FfSpeed(this.multiplier, this.label);
  final double multiplier;
  final String label;
  bool get isMax => this == FfSpeed.max;
}

class _EmulatorScreenState extends State<EmulatorScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final GameSession _session;
  EmuCore get _core => _session.core;
  late final Ticker _ticker;
  VideoShaders? _videoShaders; // null until the fragment programs finish loading

  // Fast-forward: a selected speed, a top-bar toggle, and a controller hold
  // (hold-to-fast-forward lives on physical controllers — on touch both thumbs
  // are already on the gamepad).
  FfSpeed _ffSpeed = FfSpeed.x3;
  bool _ffToggle = false;
  bool _ffControllerHold = false;
  bool get _ffOn => _ffToggle || _ffControllerHold;

  // Physical controllers / keyboard. Touch and controller key masks are OR'd.
  final GamepadChannel _gamepad = GamepadChannel();
  InputRouter? _router;
  StreamSubscription<RawInputEvent>? _inputSub;
  bool _controllerActive = false; // hides the on-screen pad while true
  bool _menuOpen = false;
  bool _leaving = false; // leaving the game: don't re-assert immersive bars

  // On-screen gamepad layout (portrait + landscape), opacity, haptics.
  final LayoutRepository _layoutRepo = LayoutRepository(FileLayoutStore());
  LayoutSettings? _layout;
  bool _editing = false;

  // Per-game cheats; the active codes are pushed to the core once loaded and
  // again whenever the list changes.
  late final CheatRepository _cheatRepo =
      CheatRepository(FileCheatStore(widget.game.id));
  CheatList? _cheats;

  // Cartridge hardware (M3): detected from the game's 4-char code, then driven
  // by the phone's sensors / vibration via [CartridgeSensors].
  late final CartridgeHardware _hardware =
      widget.hardware ?? GbaCore.hardwareForCode(widget.game.gameCode);
  late final CartridgeSensors _sensors = CartridgeSensors(_core, _hardware);
  int _solarLevel = 8; // manual solar brightness 0..10 (shown for solar games)

  // Network link (debug, pre-M3): host/join a real net link over Wi-Fi with
  // manual IP entry, on the running game, to validate real trades/battles.
  final WifiLock _wifi = WifiLock();
  final WifiDiscovery _discovery = WifiDiscovery(); // M3: mDNS host advertise/browse
  Timer? _netPoll;
  NetLinkState _netState = NetLinkState.none;
  bool _netActive = false;
  static const int _netPort = 47821;
  GbaCore? get _gbaCore => _core is GbaCore ? _core as GbaCore : null;

  // v2.1 rollback study: recording every link transfer to a CSV for offline
  // analysis. Null path = not recording.
  String? _tracePath;
  bool get _tracing => _tracePath != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session = GameSession(widget.game,
        resume: widget.resume, coreFactory: widget.coreFactory, onToast: _toast)
      ..addListener(_onSessionChanged)
      ..start();
    _ticker = createTicker(_onTick);
    if (_session.error == null) _ticker.start();
    _initInput();
    _layoutRepo.load().then((l) {
      if (!mounted) return;
      setState(() {
        _layout = l;
        _ffSpeed = FfSpeed.values[l.ffSpeedIndex.clamp(0, FfSpeed.values.length - 1)];
      });
      _applySystemUi();
      _sensors.start(
        rumbleEnabled: l.rumble,
        orientation: MediaQuery.maybeOf(context)?.orientation ?? Orientation.portrait,
        tiltSensitivity: l.tiltSensitivity,
        gyroSensitivity: l.gyroSensitivity,
      );
    });
    _cheatRepo.load().then((c) {
      if (!mounted) return;
      _cheats = c;
      _applyCheats(); // push the saved enabled codes to the running core
    });
    // Load the filter shaders (cached across games); until ready, filters that
    // need a shader fall back to a sharp draw.
    _videoShaders = VideoShaders.instance;
    VideoShaders.load().then((s) {
      if (mounted) setState(() => _videoShaders = s);
    });
    _applySystemUi();
  }

  /// Immersive (bars hidden) while a game is open, if the setting allows.
  void _applySystemUi() {
    final hide = _layout?.hideSystemBars ?? true;
    SystemChrome.setEnabledSystemUIMode(
        hide ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
  }

  @override
  void didChangeMetrics() {
    // Android can restore the bars on rotation/fold — re-assert immersive.
    // But NOT while leaving: we deliberately restored edge-to-edge in _leave,
    // and re-hiding here (during the auto-save await, before the pop) is what
    // left the library with a 0 top inset and content under the status bar.
    if (_leaving) return;
    _applySystemUi();
  }

  Future<void> _initInput() async {
    final mappings = ControllerMappings(FileMappingStore());
    await mappings.load();
    if (!mounted) return;
    _router = InputRouter(
      mappings,
      onKeys: _session.setControllerKeys,
      onFastForward: (held) {
        _ffControllerHold = held;
        _applyFastForward();
      },
      onMenu: () {
        if (!_menuOpen) _openMenu();
      },
    );
    _inputSub = _gamepad.events.listen((event) {
      if (_router?.handle(event) != null && !_controllerActive) {
        setState(() => _controllerActive = true); // a controller is in use
      }
    });
    _gamepad.start();
  }

  // The session decoded a new frame (or changed): repaint.
  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  // Display loop: advance the session (frame + events), then drive rumble.
  void _onTick(Duration _) {
    _session.tick();
    _sensors.pollRumble(); // drive the vibration motor from cartridge rumble
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Pause emulation + audio in the background and auto-save, in case the OS
    // kills us while backgrounded. Battery data is already safe.
    final active = state == AppLifecycleState.resumed;
    if (active) _applySystemUi(); // Android restores bars across background
    if (active) {
      _session.onForeground();
    } else {
      _session.onBackground();
    }
  }

  Future<void> _leave() async {
    _leaving = true; // stop didChangeMetrics from re-hiding the bars
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge); // restore bars
    if (_session.error == null) await _session.autoSave(awaitThumbnail: true);
    if (mounted) Navigator.of(context).pop();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 1)));
  }

  // --- fast-forward ---------------------------------------------------------

  void _applyFastForward() {
    if (_ffOn) {
      if (_ffSpeed.isMax) {
        _core.setUnthrottled(true);
      } else {
        _core.setUnthrottled(false);
        _core.setSpeed(_ffSpeed.multiplier);
      }
    } else {
      _core.setUnthrottled(false);
      _core.setSpeed(1.0);
    }
    setState(() {});
  }

  void _toggleFastForward() {
    _ffToggle = !_ffToggle;
    _applyFastForward();
  }

  void _chooseSpeed(FfSpeed speed) {
    _ffSpeed = speed;
    final settings = _layout;
    if (settings != null) {
      settings.ffSpeedIndex = speed.index;
      _layoutRepo.save(settings); // persist so Settings + next game agree
    }
    if (_ffOn) {
      _applyFastForward();
    } else {
      setState(() {});
    }
  }

  Future<void> _openStates() async {
    _core.pause();
    await showStateSlots(
      context,
      states: widget.game.states,
      title: _core.title.isEmpty ? widget.game.name : _core.title,
      onSave: _session.saveState,
      onLoad: _session.loadState,
    );
    if (mounted) _core.resume();
  }

  // --- cheats ---------------------------------------------------------------

  /// Pushes the currently enabled codes to the core (replacing any previous).
  void _applyCheats() {
    if (_session.error != null) return;
    final cheats = _cheats;
    if (cheats == null) return;
    _core.setCheats(cheats.toPayload(), id: _session.newRequestId());
  }

  Future<void> _openCheats() async {
    final cheats = _cheats;
    if (cheats == null) return; // still loading
    _core.pause();
    await showCheats(
      context,
      list: cheats,
      title: 'Cheats — ${_core.title.isEmpty ? widget.game.name : _core.title}',
      onChanged: (updated) {
        _cheats = updated;
        _cheatRepo.save(updated); // persist per-game
        _applyCheats(); // live-update the running core
      },
    );
    if (mounted) _core.resume();
  }

  // A motion-sensitivity slider for the in-game menu (0.25x..3x, 1x = base).
  Widget _sensitivitySlider({
    required IconData icon,
    required String label,
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 20, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(icon),
            const SizedBox(width: 12),
            Text('$label  (${value.toStringAsFixed(2)}×)'),
          ]),
          Slider(
            value: value.clamp(0.25, 3.0),
            min: 0.25,
            max: 3.0,
            divisions: 11,
            label: '${value.toStringAsFixed(2)}×',
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Future<void> _openMenu() async {
    _menuOpen = true;
    _core.pause();
    await showModalBottomSheet<void>(
      context: context,
      // Scroll-controlled so the sheet sizes to its content (all items visible
      // in portrait) and scrolls instead of clipping when the list is taller
      // than the screen (e.g. landscape). A plain Column clipped the last items.
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              leading: const Icon(Icons.bookmarks_outlined),
              title: const Text('Save states'),
              onTap: () {
                Navigator.pop(context);
                _openStates();
              },
            ),
            ListTile(
              leading: const Icon(Icons.videogame_asset_outlined),
              title: const Text('Cheats'),
              enabled: _cheats != null,
              onTap: () {
                Navigator.pop(context);
                _openCheats();
              },
            ),
            ListTile(
              leading: const Icon(Icons.fast_forward),
              title: const Text('Fast-forward speed'),
              trailing: Wrap(spacing: 4, children: [
                for (final s in FfSpeed.values)
                  ChoiceChip(
                    label: Text(s.label),
                    selected: _ffSpeed == s,
                    onSelected: (_) {
                      _chooseSpeed(s);
                      setSheet(() {});
                    },
                  ),
              ]),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Edit button layout'),
              onTap: () {
                Navigator.pop(context);
                _enterEditMode();
              },
            ),
            if (_layout != null) ...[
              SwitchListTile(
                secondary: const Icon(Icons.vibration),
                title: const Text('Haptics'),
                value: _layout!.haptics,
                onChanged: (v) {
                  setState(() => _layout!.haptics = v);
                  _layoutRepo.save(_layout!);
                  setSheet(() {});
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.fullscreen),
                title: const Text('Hide system bars'),
                value: _layout!.hideSystemBars,
                onChanged: (v) {
                  setState(() => _layout!.hideSystemBars = v);
                  _layoutRepo.save(_layout!);
                  _applySystemUi();
                  setSheet(() {});
                },
              ),
            ],
            // Motion control (tilt/gyro): a neutral-pose reset.
            if (_hardware.hasMotion)
              ListTile(
                leading: const Icon(Icons.explore_outlined),
                title: const Text('Recenter motion'),
                subtitle: const Text('Set the current tilt as level'),
                onTap: () {
                  _sensors.recenter();
                  Navigator.pop(context);
                },
              ),
            if (_hardware.hasTilt)
              _sensitivitySlider(
                icon: Icons.screen_rotation_outlined,
                label: 'Tilt sensitivity',
                value: _layout!.tiltSensitivity,
                onChanged: (v) {
                  setState(() => _layout!.tiltSensitivity = v);
                  _layoutRepo.save(_layout!);
                  _sensors.setTiltSensitivity(v);
                  setSheet(() {});
                },
              ),
            if (_hardware.hasGyro)
              _sensitivitySlider(
                icon: Icons.threesixty,
                label: 'Gyro sensitivity',
                value: _layout!.gyroSensitivity,
                onChanged: (v) {
                  setState(() => _layout!.gyroSensitivity = v);
                  _layoutRepo.save(_layout!);
                  _sensors.setGyroSensitivity(v);
                  setSheet(() {});
                },
              ),
            // Solar sensor: a manual brightness slider (phone light sensors vary).
            if (_hardware.hasSolar)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(children: [
                      Icon(Icons.wb_sunny_outlined),
                      SizedBox(width: 12),
                      Text('Sunlight (manual)'),
                    ]),
                    Slider(
                      value: _solarLevel.toDouble(),
                      min: 0,
                      max: 10,
                      divisions: 10,
                      label: '$_solarLevel',
                      onChanged: (v) {
                        setState(() => _solarLevel = v.round());
                        _sensors.setManualSolar(_solarLevel);
                        setSheet(() {});
                      },
                    ),
                  ],
                ),
              ),
            if (_gbaCore != null)
              ListTile(
                leading: Icon(_netActive ? Icons.link_off : Icons.wifi_tethering),
                title: Text(_netActive
                    ? 'Link over Wi-Fi: disconnect'
                    : 'Link over Wi-Fi · Experimental'),
                subtitle: Text(_netActive
                    ? _netStatusText()
                    : 'Play with another phone over Wi-Fi. Experimental — runs '
                        'slower than a local two-game link.'),
                onTap: () {
                  Navigator.pop(context);
                  if (_netActive) {
                    _stopNetLink();
                  } else {
                    _openNetLink();
                  }
                },
              ),
            // v2.1 rollback study tooling (debug). The trace toggle only makes
            // sense while a link is live (that's when transfers happen); the
            // timing probe just needs a running core.
            if (_gbaCore != null && _netActive)
              SwitchListTile(
                secondary: Icon(_tracing ? Icons.fiber_manual_record : Icons.fiber_manual_record_outlined,
                    color: _tracing ? Colors.red : null),
                title: const Text('Record link trace'),
                subtitle: Text(_tracing
                    ? 'Recording — ${_gbaCore!.netTraceCount} transfers. Turn off to export.'
                    : 'Log every link transfer to a file for the rollback study.'),
                value: _tracing,
                onChanged: (on) async {
                  if (on) {
                    await _startTrace();
                  } else {
                    Navigator.pop(context);
                    await _stopTraceAndShare();
                    return;
                  }
                  setSheet(() {});
                },
              ),
            if (_gbaCore != null)
              ListTile(
                leading: const Icon(Icons.speed),
                title: const Text('Rollback timing probe'),
                subtitle: const Text('Measure snapshot size/time + resim cost on this device'),
                onTap: () {
                  Navigator.pop(context);
                  _runRollbackProbe();
                },
              ),
            ListTile(
              leading: const Icon(Icons.restart_alt),
              title: const Text('Reset game'),
              onTap: () {
                Navigator.pop(context);
                _core.request(GbaCmd.reset, id: _session.newRequestId());
              },
            ),
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('Exit game'),
              onTap: () {
                Navigator.pop(context);
                _leave();
              },
            ),
          ]),
          ),
        ),
      ),
    );
    _menuOpen = false;
    _applySystemUi(); // a sheet can reveal the bars; re-assert
    if (mounted && !_editing) _core.resume();
  }

  // --- network link (debug, pre-M3) ------------------------------------------

  String _netStatusText() {
    final speed = _netLinkSpeedPct();
    return switch (_netState) {
      NetLinkState.connecting => 'Connecting…',
      NetLinkState.ready =>
        speed == null ? 'Connected' : 'Connected · ~$speed% speed',
      NetLinkState.rejected => 'Rejected (version/role mismatch)',
      NetLinkState.lost => 'Connection lost',
      NetLinkState.none => '—',
    };
  }

  // Projected % of full speed from the live RTT under the measured 9-tpf load.
  int? _netLinkSpeedPct() {
    final rtt = _gbaCore?.netRtt ?? -1;
    if (rtt < 0) return null;
    final fps = 1000.0 / (16.7 + 9 * rtt);
    return (fps / GbaCore.framesPerSecond * 100).clamp(0, 100).round();
  }

  Future<void> _openNetLink() async {
    final ipController = TextEditingController();
    var host = true;
    var localIps = const <String>[];
    try {
      final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      localIps = [for (final i in ifaces) for (final a in i.addresses) a.address];
    } catch (_) {/* best effort */}
    if (!mounted) return;
    // Live list of hosts discovered on the LAN (while the Join tab is shown).
    Stream<List<DiscoveredHost>>? found;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
                16, 16, 16, MediaQuery.of(context).viewInsets.bottom + 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Link over Wi-Fi · Experimental',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                const Text('Both phones on the same Wi-Fi. One hosts; the other '
                    'joins (pick it from the list below, or type the IP). Then open '
                    'the Cable Club in each game. Runs slower than a local link.'),
                const SizedBox(height: 12),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(
                        value: true, label: Text('Host'), icon: Icon(Icons.wifi_tethering)),
                    ButtonSegment(
                        value: false, label: Text('Join'), icon: Icon(Icons.login)),
                  ],
                  selected: {host},
                  onSelectionChanged: (s) => setSheet(() {
                    host = s.first;
                    if (host) {
                      found = null;
                      _discovery.stopDiscovery();
                    } else {
                      found = _discovery.discover(); // browse while on the Join tab
                    }
                  }),
                ),
                const SizedBox(height: 12),
                if (host) ...[
                  const Text('Other phones on this Wi-Fi will see this one in their '
                      'Join list. Or share your IP:'),
                  if (localIps.isEmpty)
                    const Text('(no Wi-Fi address found)')
                  else
                    for (final ip in localIps)
                      SelectableText('$ip : $_netPort',
                          style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.pop(context);
                      _startNetLink('127.0.0.1', true);
                    },
                    icon: const Icon(Icons.wifi_tethering),
                    label: const Text('Start hosting'),
                  ),
                ] else ...[
                  const Text('Nearby hosts:'),
                  const SizedBox(height: 4),
                  SizedBox(
                    height: 140,
                    child: StreamBuilder<List<DiscoveredHost>>(
                      stream: found,
                      builder: (context, snap) {
                        final hosts = snap.data ?? const <DiscoveredHost>[];
                        if (hosts.isEmpty) {
                          return const Center(
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                    width: 16, height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2)),
                                SizedBox(width: 10),
                                Text('Searching…'),
                              ],
                            ),
                          );
                        }
                        return ListView(
                          children: [
                            for (final h in hosts)
                              ListTile(
                                key: Key('wifiHost_${h.host}'),
                                leading: const Icon(Icons.smartphone),
                                title: Text(h.name),
                                subtitle: Text('${h.host} : ${h.port}'),
                                onTap: () {
                                  Navigator.pop(context);
                                  _startNetLink(h.host, false, port: h.port);
                                },
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  const Divider(),
                  TextField(
                    controller: ipController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                        labelText: "Or enter the host's IP",
                        hintText: 'e.g. 192.168.0.42'),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () {
                      final ip = ipController.text.trim();
                      if (ip.isEmpty) return;
                      Navigator.pop(context);
                      _startNetLink(ip, false);
                    },
                    icon: const Icon(Icons.link),
                    label: const Text('Connect'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    await _discovery.stopDiscovery(); // browsing stops when the sheet closes
    ipController.dispose();
  }

  Future<void> _startNetLink(String host, bool isHost, {int? port}) async {
    final core = _gbaCore;
    if (core == null) return;
    // M4 safety: cheats can desync a link and corrupt a trade/battle — warn first.
    if ((_cheats?.active.isNotEmpty ?? false) && mounted) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Cheats are on'),
          content: const Text(
              'Active cheats can desync a Wi-Fi link and corrupt a trade or '
              'battle. For a safe session, turn them off first.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(
                onPressed: () => Navigator.pop(ctx, true), child: const Text('Link anyway')),
          ],
        ),
      );
      if (go != true) return;
    }
    // M4 safety: snapshot the battery save before the session so an interrupted
    // trade can be rolled back (restore via the game's "Restore save backup").
    try {
      final store = await SaveBackupStore.open();
      await store.backup(widget.game.id, widget.game.save,
          label: 'before Wi-Fi link session');
    } catch (_) {/* best effort — never block linking on a backup hiccup */}
    final p = port ?? _netPort;
    await _wifi.acquire();
    if (!core.linkNet(host, p, isHost: isHost)) {
      await _wifi.release();
      _toast('Could not open the network link');
      return;
    }
    // Host: advertise on the LAN so a joiner finds us without typing an IP (M3).
    if (isHost) {
      final name = _core.title.isEmpty ? widget.game.name : _core.title;
      await _discovery.advertise(name: name, port: p);
    }
    setState(() {
      _netActive = true;
      _netState = NetLinkState.connecting;
    });
    _netPoll = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final c = _gbaCore;
      if (c == null || !_netActive) return;
      // A game reset / save-state load force-detached the link on the core side
      // (it can't survive either without wedging the game). Finish the teardown.
      if (c.netTookReset) {
        _toast('Link ended (game reset)');
        _stopNetLink();
        return;
      }
      final st = c.netState;
      if (st == NetLinkState.lost && _netState != NetLinkState.lost) {
        _onLinkLost(); // M4: surface a proper "Connection lost" dialog
        return;
      }
      if (st != _netState) {
        if (st == NetLinkState.ready) _toast('Link connected');
        if (st == NetLinkState.rejected) _toast('Link rejected (version/role mismatch)');
      }
      setState(() => _netState = st); // also refreshes the live speed readout
    });
  }

  // M4: the Wi-Fi link dropped mid-session. Tell the player clearly and point them
  // at the pre-session save backup in case a trade was interrupted, then tear the
  // dead link down.
  Future<void> _onLinkLost() async {
    _netPoll?.cancel();
    _netPoll = null;
    if (mounted) setState(() => _netState = NetLinkState.lost);
    if (mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Connection lost'),
          content: const Text(
              'The Wi-Fi link dropped. If a trade was in progress it may not have '
              'completed — your save was backed up before the session, so you can '
              'roll it back from the game’s “Restore save backup” menu if needed.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK')),
          ],
        ),
      );
    }
    await _stopNetLink();
  }

  Future<void> _stopNetLink() async {
    _netPoll?.cancel();
    _netPoll = null;
    // v2.1: flush+close any trace before the driver detaches (no transfers after).
    if (_tracing) {
      _gbaCore?.netTraceStop();
      _tracePath = null;
    }
    _gbaCore?.linkNetDestroy();
    await _discovery.stopAdvertise(); // stop advertising when the host leaves
    await _wifi.release();
    if (mounted) {
      setState(() {
        _netActive = false;
        _netState = NetLinkState.none;
      });
    }
  }

  // --- v2.1 rollback study tooling (debug) ----------------------------------

  /// Starts recording every link transfer to a per-session CSV under
  /// `<docs>/gba/link_traces/`. See docs/rollback-study-howto.md.
  Future<void> _startTrace() async {
    final core = _gbaCore;
    if (core == null) return;
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'gba', 'link_traces'));
    await dir.create(recursive: true);
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final path = p.join(dir.path, '${widget.game.id}-$ts.csv');
    core.netTraceStart(path);
    setState(() => _tracePath = path);
  }

  /// Stops the active trace and offers it via the OS share sheet.
  Future<void> _stopTraceAndShare() async {
    final core = _gbaCore;
    final path = _tracePath;
    if (core == null || path == null) return;
    final count = core.netTraceCount;
    core.netTraceStop();
    setState(() => _tracePath = null);
    if (!mounted) return;
    try {
      await Share.shareXFiles([XFile(path, mimeType: 'text/csv')],
          subject: 'Pocket link trace',
          text: 'GBA link transfer trace ($count transfers) — rollback study.');
    } catch (_) {
      _toast('Trace saved: ${p.basename(path)}');
    }
  }

  /// Runs the A35 rollback timing probe on-device and shows the results, with a
  /// share button. See docs/rollback-study-howto.md step (d).
  Future<void> _runRollbackProbe() async {
    final core = _gbaCore;
    if (core == null) return;
    _toast('Measuring…');
    try {
      final ev = await _session.awaitCommand(GbaCmd.rollbackProbe,
          timeout: const Duration(seconds: 10));
      if (!ev.ok) {
        _toast('Probe failed');
        return;
      }
    } on TimeoutException {
      _toast('Probe timed out');
      return;
    }
    final r = core.rollbackProbe;
    final kb = (r.bytes / 1024).toStringAsFixed(0);
    final frameMs = (r.frameUs / 1000);
    final summary = StringBuffer()
      ..writeln('Pocket rollback timing probe')
      ..writeln('device: ${Platform.operatingSystem}')
      ..writeln('game: ${widget.game.name} (${widget.game.gameCode})')
      ..writeln('snapshot: ${r.bytes} bytes (~$kb KB)')
      ..writeln('snapshot time: ${(r.snapUs / 1000).toStringAsFixed(2)} ms')
      ..writeln('resim: ${frameMs.toStringAsFixed(2)} ms/frame');
    for (var d = 1; d <= 4; d++) {
      final cost = (r.snapUs + d * r.frameUs) / 1000;
      summary.writeln('rollback depth $d: ~${cost.toStringAsFixed(2)} ms '
          '(1 snapshot + $d frame${d == 1 ? '' : 's'})');
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rollback timing probe'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Snapshot: ${r.bytes} bytes (~$kb KB)'),
              Text('Snapshot time: ${(r.snapUs / 1000).toStringAsFixed(2)} ms'),
              Text('Resim: ${frameMs.toStringAsFixed(2)} ms/frame'),
              const SizedBox(height: 8),
              const Text('Estimated cost per mispredict:'),
              for (var d = 1; d <= 4; d++)
                Text('  depth $d: '
                    '~${((r.snapUs + d * r.frameUs) / 1000).toStringAsFixed(2)} ms'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Share.share(summary.toString(),
                subject: 'Pocket rollback timing probe'),
            child: const Text('Share'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  void _enterEditMode() {
    _core.pause();
    setState(() => _editing = true);
  }

  void _commitLayout(Orientation o, GamepadLayout layout, double opacity) {
    final settings = _layout;
    if (settings == null) return;
    settings.setCustom(o, layout);
    settings.opacity = opacity;
    _layoutRepo.save(settings);
    setState(() => _editing = false);
    _applySystemUi();
    _core.resume();
  }

  void _resetLayout(Orientation o) {
    final settings = _layout;
    if (settings == null) return;
    settings.resetToAuto(o); // back to the adaptive default
    _layoutRepo.save(settings);
    setState(() => _editing = false);
    _applySystemUi();
    _core.resume();
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    WidgetsBinding.instance.removeObserver(this);
    _inputSub?.cancel();
    _gamepad.dispose();
    _sensors.dispose(); // unsubscribe sensors + stop the vibration motor
    _ticker.dispose();
    _netPoll?.cancel();
    if (_netActive) {
      _gbaCore?.linkNetDestroy(); // detach + join the socket thread while the core runs
      _wifi.release();
    }
    _discovery.dispose(); // stop any advertise/browse + close the channel stream
    _session.removeListener(_onSessionChanged);
    _session.dispose(); // stops the thread, flushes the save, frees the frame
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final error = _session.error;
    if (error != null) {
      return Scaffold(appBar: AppBar(), body: Center(child: Text(error)));
    }
    final settings = _layout;
    if (settings == null) {
      return const Scaffold(backgroundColor: Colors.black, body: SizedBox.expand());
    }
    // Keep tilt axis mapping correct as the device rotates.
    _sensors.setOrientation(MediaQuery.of(context).orientation);
    final mq = MediaQuery.of(context);
    final available = mq.size;
    final orientation = mq.orientation;
    // Keep the game and every control clear of cutouts, system bars and the
    // system gesture zones.
    final vp = mq.viewPadding;
    final gi = mq.systemGestureInsets;
    final safe = EdgeInsets.fromLTRB(
      math.max(vp.left, gi.left),
      math.max(vp.top, gi.top),
      math.max(vp.right, gi.right),
      math.max(vp.bottom, gi.bottom),
    );
    final game = GamepadLayout.gameRect(
        available, safe, orientation, GamepadLayout.gbaAspect);
    // The actual frame rectangle: Fit (snapped to physical pixels) or the
    // largest integer multiple of 240x160, computed in physical pixels.
    final drawRect = videoDrawRect(game, mq.devicePixelRatio, settings.videoScaling);
    final layout = settings.resolve(
        orientation, available, safe, GamepadLayout.gbaAspect);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_editing) {
          setState(() => _editing = false);
          _applySystemUi();
          _core.resume();
        } else {
          _leave();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(children: [
          Positioned.fromRect(rect: drawRect, child: _gameImage(settings)),
          Positioned.fill(child: _controls(orientation, layout, settings, game)),
          if (settings.showSpeed && !_editing)
            Positioned(
              top: mq.viewPadding.top + 8,
              left: 8,
              child: PerfOverlay(core: _core),
            ),
          if (_netActive && !_editing)
            Positioned(
              top: mq.viewPadding.top + 8,
              right: 8,
              child: _netStatusChip(),
            ),
        ]),
      ),
    );
  }

  // Live network-link status pill (debug net link): colour by state + speed.
  Widget _netStatusChip() {
    final bad = _netState == NetLinkState.lost || _netState == NetLinkState.rejected;
    final color = bad
        ? Colors.redAccent
        : (_netState == NetLinkState.ready ? Colors.greenAccent : Colors.orangeAccent);
    return Material(
      color: Colors.black54,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.circle, size: 10, color: color),
          const SizedBox(width: 6),
          Text('Wi-Fi link (exp): ${_netStatusText()}',
              style: const TextStyle(
                  color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }

  // The game frame, rendered through the video options (scaling + filter +
  // colour correction). Painting is UI-side only, so it never slows emulation.
  Widget _gameImage(LayoutSettings s) {
    final img = _session.image;
    if (img == null) return const ColoredBox(color: Colors.black);
    return CustomPaint(
      size: Size.infinite,
      painter: GameScreenPainter(
        image: img,
        filter: s.videoFilter,
        intensity: s.filterIntensity,
        colorCorrection: s.colorCorrection,
        shaders: _videoShaders,
      ),
    );
  }

  Widget _controls(
      Orientation orientation, GamepadLayout layout, LayoutSettings settings, Rect game) {
    if (_editing) {
      return GamepadEditor(
        layout: layout,
        opacity: settings.opacity,
        landscape: orientation == Orientation.landscape,
        onCommit: (l, o) => _commitLayout(orientation, l, o),
        onReset: () => _resetLayout(orientation),
      );
    }
    if (_controllerActive) {
      // While a physical controller is in use the on-screen pad hides;
      // touching the screen brings it back.
      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) => setState(() => _controllerActive = false),
        child: const Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Text('Controller connected — tap to show buttons',
                style: TextStyle(color: Colors.white38)),
          ),
        ),
      );
    }
    // Inherits the app's orange-on-black theme (pressed = orange).
    return GbaGamepad(
      layout: layout,
      opacity: settings.opacity,
      haptics: settings.haptics,
      gameRect: game,
      onKeysChanged: _session.setTouchKeys,
      onFastForward: _toggleFastForward,
      onMenu: _openMenu,
    );
  }
}
