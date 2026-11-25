// Runs two games linked over the in-process link cable (v2.0 M1). Built from two
// GameSessions plus the shared GameScreenPainter and GbaGamepad.
//
// Layout: portrait = game 1 on top, game 2 below; landscape = side by side. The
// two screens together have the aspect of a doubled GBA, so each half is exactly
// one 240x160 screen, drawn with the current video settings. The ACTIVE game has
// an accent outline drawn OUTSIDE its picture. Controls (on-screen gamepad +
// physical controller) drive the active game only; its audio plays while the
// other is muted. A "Switch" button and tapping a screen change the active game.
//
// While linked, save states / fast-forward / rewind are disabled; battery saves
// keep working. Both games' battery saves are backed up before the session, and
// both are auto-saved on leave.

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../emulator/game_library.dart';
import '../emulator/game_session.dart';
import '../emulator/gba_core.dart';
import '../emulator/save_backup.dart';
import '../input/controller_mappings.dart';
import '../input/gamepad_channel.dart';
import '../input/input_router.dart';
import 'gamepad.dart';
import 'gamepad_layout.dart';
import 'perf_overlay.dart';
import 'theme.dart';
import 'video.dart';

class LinkedEmulatorScreen extends StatefulWidget {
  const LinkedEmulatorScreen({
    super.key,
    required this.gameA,
    required this.gameB,
    this.coreFactory = GbaCore.new,
    this.backupStore,
  });

  /// The two different games (gameA drives as player 0, gameB as player 1).
  final GameFiles gameA;
  final GameFiles gameB;

  /// Builds each session's core. Tests inject a fake (no native bridge).
  final EmuCore Function() coreFactory;

  /// Where pre-session battery backups go. Defaults to the app store; tests
  /// inject a temp-dir store.
  final SaveBackupStore? backupStore;

  @override
  State<LinkedEmulatorScreen> createState() => _LinkedEmulatorScreenState();
}

class _LinkedEmulatorScreenState extends State<LinkedEmulatorScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final GameSession _a;
  late final GameSession _b;
  late final Ticker _ticker;
  EmuLink? _link;
  int _active = 0; // 0 = game A, 1 = game B

  final GamepadChannel _gamepad = GamepadChannel();
  InputRouter? _router;
  StreamSubscription<RawInputEvent>? _inputSub;
  bool _controllerActive = false;
  bool _leaving = false;

  final LayoutRepository _layoutRepo = LayoutRepository(FileLayoutStore());
  LayoutSettings? _layout;
  VideoShaders? _videoShaders;

  GameSession get _activeSession => _active == 0 ? _a : _b;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _a = GameSession(widget.gameA, coreFactory: widget.coreFactory, onToast: _toast)
      ..addListener(_onChanged)
      ..start();
    _b = GameSession(widget.gameB, coreFactory: widget.coreFactory, onToast: _toast)
      ..addListener(_onChanged)
      ..start();
    _ticker = createTicker(_onTick);
    _startLinked();
    _initInput();
    _layoutRepo.load().then((l) {
      if (!mounted) return;
      setState(() => _layout = l);
      _applySystemUi();
    });
    _videoShaders = VideoShaders.instance;
    VideoShaders.load().then((s) {
      if (mounted) setState(() => _videoShaders = s);
    });
    _applySystemUi();
  }

  // Backs up both battery saves, then links the two running cores. The backup
  // is the safety net if a trade is interrupted (M4 adds restore UI).
  Future<void> _startLinked() async {
    if (_a.error != null || _b.error != null) return;
    final store = widget.backupStore ?? await SaveBackupStore.open();
    await store.backup(widget.gameA.id, widget.gameA.save,
        label: 'before link session with ${widget.gameB.name}');
    await store.backup(widget.gameB.id, widget.gameB.save,
        label: 'before link session with ${widget.gameA.name}');
    if (!mounted) return;
    _link = _a.core.linkLocal(_b.core); // A = player 0, B = player 1
    _applyActiveAudio();
    _ticker.start();
  }

  void _applySystemUi() {
    final hide = _layout?.hideSystemBars ?? true;
    SystemChrome.setEnabledSystemUIMode(
        hide ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
  }

  @override
  void didChangeMetrics() {
    if (_leaving) return;
    _applySystemUi();
  }

  Future<void> _initInput() async {
    final mappings = ControllerMappings(FileMappingStore());
    await mappings.load();
    if (!mounted) return;
    _router = InputRouter(
      mappings,
      onKeys: (mask) => _activeSession.setControllerKeys(mask),
      onFastForward: (_) {}, // fast-forward disabled while linked
      onMenu: _openMenu,
    );
    _inputSub = _gamepad.events.listen((event) {
      if (_router?.handle(event) != null && !_controllerActive) {
        setState(() => _controllerActive = true);
      }
    });
    _gamepad.start();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  void _onTick(Duration _) {
    _a.tick();
    _b.tick();
  }

  // --- active game ----------------------------------------------------------

  void _setActive(int index) {
    if (_active == index) return;
    // Release the now-inactive game's inputs so held buttons don't stick.
    _activeSession
      ..setTouchKeys(0)
      ..setControllerKeys(0);
    setState(() => _active = index);
    _applyActiveAudio();
  }

  void _applyActiveAudio() {
    _a.core.setAudioMuted(_active != 0);
    _b.core.setAudioMuted(_active != 1);
  }

  void _onTouchKeys(int mask) => _activeSession.setTouchKeys(mask);

  // --- app lifecycle / leaving ----------------------------------------------

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active) _applySystemUi();
    if (active) {
      _a.onForeground();
      _b.onForeground();
    } else {
      _a.onBackground();
      _b.onBackground();
    }
  }

  Future<void> _leave() async {
    _leaving = true;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _link?.dispose(); // end the link first so the cores return to solo
    _link = null;
    await _a.autoSave(awaitThumbnail: true);
    await _b.autoSave(awaitThumbnail: true);
    if (mounted) Navigator.of(context).pop();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
          content: Text(message), duration: const Duration(seconds: 1)));
  }

  Future<void> _openMenu() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.swap_horiz),
            title: Text('Switch to ${_active == 0 ? widget.gameB.name : widget.gameA.name}'),
            onTap: () {
              Navigator.pop(context);
              _setActive(1 - _active);
            },
          ),
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text('Save states & fast-forward are off while linked'),
            enabled: false,
          ),
          ListTile(
            leading: const Icon(Icons.close),
            title: const Text('Leave link'),
            onTap: () {
              Navigator.pop(context);
              _leave();
            },
          ),
        ]),
      ),
    );
    _applySystemUi();
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    WidgetsBinding.instance.removeObserver(this);
    _inputSub?.cancel();
    _gamepad.dispose();
    _ticker.dispose();
    _link?.dispose(); // tear the link down before the cores stop
    _a.removeListener(_onChanged);
    _b.removeListener(_onChanged);
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  // --- build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (_a.error != null || _b.error != null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(_a.error ?? _b.error!)),
      );
    }
    final settings = _layout;
    if (settings == null) {
      return const Scaffold(backgroundColor: Colors.black, body: SizedBox.expand());
    }
    final mq = MediaQuery.of(context);
    final available = mq.size;
    final orientation = mq.orientation;
    final portrait = orientation == Orientation.portrait;
    final vp = mq.viewPadding;
    final gi = mq.systemGestureInsets;
    final safe = EdgeInsets.fromLTRB(
      vp.left > gi.left ? vp.left : gi.left,
      vp.top > gi.top ? vp.top : gi.top,
      vp.right > gi.right ? vp.right : gi.right,
      vp.bottom > gi.bottom ? vp.bottom : gi.bottom,
    );

    // Combined two-screen region (doubled-GBA aspect), split into two halves.
    final combinedAspect = portrait ? 240 / 320 : 480 / 160;
    final combined =
        GamepadLayout.gameRect(available, safe, orientation, combinedAspect);
    final Rect rectA, rectB;
    if (portrait) {
      final h = combined.height / 2;
      rectA = Rect.fromLTWH(combined.left, combined.top, combined.width, h);
      rectB = Rect.fromLTWH(combined.left, combined.top + h, combined.width, h);
    } else {
      final w = combined.width / 2;
      rectA = Rect.fromLTWH(combined.left, combined.top, w, combined.height);
      rectB = Rect.fromLTWH(combined.left + w, combined.top, w, combined.height);
    }
    final layout = settings.resolve(orientation, available, safe, combinedAspect);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(children: [
          _gameView(_a, rectA, 0, settings, mq.devicePixelRatio),
          _gameView(_b, rectB, 1, settings, mq.devicePixelRatio),
          if (!_controllerActive)
            Positioned.fill(
              child: GbaGamepad(
                layout: layout,
                opacity: settings.opacity,
                haptics: settings.haptics,
                gameRect: combined,
                onKeysChanged: _onTouchKeys,
                onFastForward: () =>
                    _toast('Fast-forward is disabled while linked'),
                onMenu: _openMenu,
              ),
            )
          else
            Positioned.fill(
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) => setState(() => _controllerActive = false),
              ),
            ),
          // Switch button, clear of the two screens (top-right safe corner).
          Positioned(
            top: safe.top + 8,
            right: safe.right + 8,
            child: _switchButton(context.c),
          ),
          if (settings.showSpeed) ...[
            _perf(_a, rectA),
            _perf(_b, rectB),
          ],
        ]),
      ),
    );
  }

  Widget _switchButton(AppColors c) => Material(
        color: c.accent,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _setActive(1 - _active),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.swap_horiz, color: Colors.black, size: 20),
              SizedBox(width: 6),
              Text('Switch',
                  style: TextStyle(color: Colors.black, fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      );

  Widget _perf(GameSession s, Rect rect) => Positioned(
        left: rect.left + 6,
        top: rect.top + 6,
        child: PerfOverlay(core: s.core),
      );

  // One game's picture within [rect], with the active one outlined OUTSIDE the
  // picture, and a tap anywhere on it switching to that game.
  Widget _gameView(
      GameSession s, Rect rect, int index, LayoutSettings settings, double dpr) {
    final draw = videoDrawRect(rect, dpr, settings.videoScaling);
    final local = draw.shift(-rect.topLeft); // draw rect relative to this view
    return Positioned.fromRect(
      rect: rect,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _setActive(index),
        child: Stack(children: [
          Positioned.fromRect(rect: local, child: _picture(s)),
          if (_active == index)
            Positioned.fromRect(
              rect: local.inflate(3),
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: context.c.accent, width: 3),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
  }

  Widget _picture(GameSession s) {
    final ui.Image? img = s.image;
    if (img == null) return const ColoredBox(color: Colors.black);
    return CustomPaint(
      size: Size.infinite,
      painter: GameScreenPainter(
        image: img,
        filter: _layout!.videoFilter,
        intensity: _layout!.filterIntensity,
        colorCorrection: _layout!.colorCorrection,
        shaders: _videoShaders,
      ),
    );
  }
}
