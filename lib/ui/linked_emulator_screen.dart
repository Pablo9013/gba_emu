// Runs two games linked over the in-process link cable (v2.0 M1). Built from two
// GameSessions plus the shared GameScreenPainter and GbaGamepad.
//
// Layout: the ACTIVE game fills the normal single-player game rect, so the
// on-screen controls lay out exactly as in solo play (and never overlap it). The
// other game shows as a small picture-in-picture in the active screen's corner,
// with an accent border and a swap badge. Controls (on-screen gamepad + physical
// controller) drive the active game only; its audio plays while the other is
// muted. A "Switch" button and tapping the PiP change which game is active.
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
  Offset? _pipPos; // PiP top-left once dragged; null = default corner
  bool _bothView = false; // spectator: both games big, no gamepad
  int _delayD = 0; // fixed-delay link spike (Phase A): input-delay in transfers

  final GamepadChannel _gamepad = GamepadChannel();
  InputRouter? _router;
  StreamSubscription<RawInputEvent>? _inputSub;
  bool _controllerActive = false;
  bool _leaving = false;

  final LayoutRepository _layoutRepo = LayoutRepository(FileLayoutStore());
  LayoutSettings? _layout;
  VideoShaders? _videoShaders;

  GameSession get _activeSession => _active == 0 ? _a : _b;
  GameSession get _inactiveSession => _active == 0 ? _b : _a;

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
    _applyLinkDelay(); // fixed-delay spike: 0 by default (shipped behaviour)
    _applyActiveAudio();
    _ticker.start();
  }

  // Fixed-delay link spike (Phase A, docs/link-protocol.md §14): apply the current
  // input-delay to BOTH cores (they must match). Set it in the overworld before the
  // Cable Club so the trade/battle starts with the delay already active.
  void _applyLinkDelay() {
    _a.core.linkSetDelay(_delayD);
    _b.core.linkSetDelay(_delayD);
  }

  void _cycleLinkDelay() {
    const steps = [0, 9, 18, 27];
    final next = steps[(steps.indexOf(_delayD) + 1) % steps.length];
    setState(() => _delayD = next);
    _applyLinkDelay();
    _toast('Link delay: D = $_delayD transfers (set in overworld, then trade)');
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
            leading: const Icon(Icons.timer_outlined),
            title: Text('Link delay (debug): D = $_delayD transfers'),
            subtitle: const Text('Tap to cycle 0 → 9 → 18 → 27 (set here, then trade)'),
            onTap: () {
              Navigator.pop(context);
              _cycleLinkDelay();
            },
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
    final vp = mq.viewPadding;
    final gi = mq.systemGestureInsets;
    final safe = EdgeInsets.fromLTRB(
      vp.left > gi.left ? vp.left : gi.left,
      vp.top > gi.top ? vp.top : gi.top,
      vp.right > gi.right ? vp.right : gi.right,
      vp.bottom > gi.bottom ? vp.bottom : gi.bottom,
    );

    // The active game fills the normal single-player game rect, so the on-screen
    // controls lay out exactly as in solo play (no overlap). The other game is a
    // small picture-in-picture, tapped (or Switch) to bring it to the front.
    const gbaAspect = GamepadLayout.gbaAspect;
    final game = GamepadLayout.gameRect(available, safe, orientation, gbaAspect);
    final activeDraw =
        videoDrawRect(game, mq.devicePixelRatio, settings.videoScaling);
    final dpr = mq.devicePixelRatio;
    // Control layout: the comfortable single-player positions, reused in both
    // views (in both-view they float over the two screens, not crammed).
    final layout = settings.resolve(orientation, available, safe, gbaAspect);

    final List<Widget> children;
    if (_bothView) {
      // Both games full-size (doubled-GBA region) with the gamepad overlaid,
      // driving the active game. Switch changes which is active; Focus returns.
      final portrait = orientation == Orientation.portrait;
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
      // Both-view portrait: the gamepad's system buttons (fast-forward — disabled
      // while linked — and menu) sit over the lower game in the solo layout; move
      // them into the clear bottom corners.
      var padLayout = layout;
      if (portrait) {
        padLayout = layout.clone();
        padLayout.controls[ControlId.fastForward] =
            padLayout.controls[ControlId.fastForward]!.copyWith(cx: 0.10, cy: 0.90);
        padLayout.controls[ControlId.menu] =
            padLayout.controls[ControlId.menu]!.copyWith(cx: 0.90, cy: 0.90);
      }
      children = [
        _bothGameScreen(_a, rectA, 0, dpr, settings),
        _bothGameScreen(_b, rectB, 1, dpr, settings),
        if (!_controllerActive)
          Positioned.fill(
            child: GbaGamepad(
              layout: padLayout,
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
        // Exit / Switch controls. Portrait's gamepad fills the bottom, so there
        // they are small icon buttons in the top corners (over the games, clear of
        // every control). Landscape has a clear bottom-centre black band.
        if (portrait) ...[
          // Grouped with the relocated » / ≡ in the bottom corners, just above them.
          Positioned(
            bottom: available.height * 0.14,
            left: safe.left + 8,
            child: _iconButton(const ValueKey('both-view-exit'), Icons.fullscreen_exit,
                () => setState(() => _bothView = false), context.c),
          ),
          Positioned(
            bottom: available.height * 0.14,
            right: safe.right + 8,
            child: _iconButton(
                null, Icons.swap_horiz, () => _setActive(1 - _active), context.c),
          ),
        ] else
          Positioned(
            bottom: safe.bottom + 8,
            left: 0,
            right: 0,
            child: Center(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                KeyedSubtree(
                  key: const ValueKey('both-view-exit'),
                  child: _focusExitButton(context.c),
                ),
                const SizedBox(width: 12),
                _switchButton(context.c),
              ]),
            ),
          ),
        if (settings.showSpeed) ...[_perf(_a, rectA), _perf(_b, rectB)],
      ];
    } else {
      // PiP: default corner, or wherever it was dragged (kept on-screen on rotate).
      final pipDefault = _pipRect(activeDraw, available.shortestSide);
      final pip = _pipPos == null
          ? pipDefault
          : _clampPip(_pipPos!, pipDefault.size, available, safe) & pipDefault.size;
      children = [
        Positioned.fromRect(rect: activeDraw, child: _picture(_activeSession)),
        if (!_controllerActive)
          Positioned.fill(
            child: GbaGamepad(
              layout: layout,
              opacity: settings.opacity,
              haptics: settings.haptics,
              gameRect: game,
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
        // Double-tap the active picture to show both games (spectator). Confined
        // to the game rect — the layout keeps controls out of it — and placed
        // above the pad so the gesture actually lands.
        Positioned.fromRect(
          rect: activeDraw,
          child: GestureDetector(
            key: const ValueKey('both-view-toggle'),
            behavior: HitTestBehavior.opaque,
            onDoubleTap: () => setState(() => _bothView = true),
          ),
        ),
        // The inactive game, as a tappable + draggable picture-in-picture
        // (above the catcher so its gestures win).
        _pipView(_inactiveSession, pip, available, safe),
        // Switch button, top-right safe corner.
        Positioned(
          top: safe.top + 8,
          right: safe.right + 8,
          child: _switchButton(context.c),
        ),
        if (settings.showSpeed) _perf(_activeSession, activeDraw),
      ];
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(children: children),
      ),
    );
  }

  // One game's full-size picture in both-view, the active one accent-outlined.
  // No gestures here: the overlaid gamepad drives input, Switch changes the
  // active game and Focus exits, so a GestureDetector would just be shadowed.
  Widget _bothGameScreen(
      GameSession s, Rect rect, int index, double dpr, LayoutSettings settings) {
    final draw = videoDrawRect(rect, dpr, settings.videoScaling);
    final local = draw.shift(-rect.topLeft);
    return Positioned.fromRect(
      rect: rect,
      child: Stack(children: [
        Positioned.fromRect(rect: local, child: _picture(s)),
        if (_active == index)
          Positioned.fromRect(
            rect: local.inflate(3),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: context.c.accent, width: 3),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
      ]),
    );
  }

  // A small circular accent icon button (both-view corner controls).
  Widget _iconButton(Key? key, IconData icon, VoidCallback onTap, AppColors c) =>
      Material(
        key: key,
        color: c.accent,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Icon(icon, color: Colors.black, size: 22),
          ),
        ),
      );

  Widget _focusExitButton(AppColors c) => Material(
        color: c.accent,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _bothView = false),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.fullscreen_exit, color: Colors.black, size: 20),
              SizedBox(width: 6),
              Text('Focus',
                  style: TextStyle(color: Colors.black, fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      );

  // Picture-in-picture rect: the shorter-side-scaled thumbnail tucked into the
  // bottom-right corner of the active game's picture.
  Rect _pipRect(Rect activeDraw, double short) {
    const frac = 0.26, pad = 10.0;
    final w = short * frac;
    final h = w / GamepadLayout.gbaAspect;
    return Rect.fromLTWH(
        activeDraw.right - w - pad, activeDraw.bottom - h - pad, w, h);
  }

  // Keeps a dragged PiP of [size] fully inside the safe area.
  Offset _clampPip(Offset topLeft, Size size, Size available, EdgeInsets safe) {
    final maxX = available.width - safe.right - size.width;
    final maxY = available.height - safe.bottom - size.height;
    return Offset(
      topLeft.dx.clamp(safe.left, maxX < safe.left ? safe.left : maxX),
      topLeft.dy.clamp(safe.top, maxY < safe.top ? safe.top : maxY),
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

  // The inactive game as a picture-in-picture: accent border + swap badge. Tap
  // brings it to the front; drag moves it (kept in the safe area). Painted above
  // the gamepad so the gestures land. Flutter's arena routes a tap to onTap and a
  // drag to the pan handlers, so the two don't conflict.
  Widget _pipView(GameSession s, Rect rect, Size available, EdgeInsets safe) =>
      Positioned.fromRect(
        rect: rect,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _setActive(1 - _active),
          onPanStart: (_) => _pipPos ??= rect.topLeft,
          onPanUpdate: (d) => setState(() => _pipPos =
              _clampPip((_pipPos ?? rect.topLeft) + d.delta, rect.size, available, safe)),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: context.c.accent, width: 2),
              borderRadius: BorderRadius.circular(6),
              boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 8)],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: Stack(fit: StackFit.expand, children: [
                _picture(s),
                Positioned(
                  right: 3,
                  top: 3,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: context.c.accent,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Padding(
                      padding: EdgeInsets.all(2),
                      child: Icon(Icons.swap_horiz, size: 13, color: Colors.black),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        ),
      );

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
