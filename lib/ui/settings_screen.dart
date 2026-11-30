// App settings (v0.6): Appearance (theme + accent, with a live preview),
// Gameplay (hide bars, vibrate, fast-forward, controllers) and System (BIOS,
// About). All settings persist through the shared [LayoutSettings]; theme
// changes apply live because [onChanged] rebuilds the app's MaterialApp.

import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../cloud/cloud_manager.dart';
import '../cloud/cloud_sync.dart' show SyncStatus;
import '../emulator/game_library.dart';
import 'emulator_screen.dart' show FfSpeed;
import 'gamepad_layout.dart';
import 'link_test_screen.dart';
import 'theme.dart';
import 'video.dart';
import 'widgets.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.library,
    required this.settings,
    required this.onChanged,
    required this.onAbout,
    required this.onControls,
    required this.version,
    required this.cloud,
  });

  final GameLibrary library;
  final CloudManager cloud;
  final LayoutSettings settings;
  final VoidCallback onChanged; // persist + rebuild the themed app
  final VoidCallback onAbout;
  final VoidCallback onControls;
  final String version;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  LayoutSettings get s => widget.settings;

  // Video preview: a synthetic 240x160 frame rendered through the same painter
  // the game uses, so the preview matches the real thing.
  ui.Image? _previewImage;
  VideoShaders? _videoShaders;

  // Cloud saves UI state.
  bool _cloudBusy = false;
  String? _cloudStatus;

  @override
  void initState() {
    super.initState();
    buildVideoTestPattern().then((img) {
      if (mounted) setState(() => _previewImage = img);
    });
    _videoShaders = VideoShaders.instance;
    VideoShaders.load().then((sh) {
      if (mounted) setState(() => _videoShaders = sh);
    });
  }

  @override
  void dispose() {
    _previewImage?.dispose();
    super.dispose();
  }

  // Mutate a setting, persist and re-theme live.
  void _change(VoidCallback mutate) {
    setState(mutate);
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return ScrimmedScaffold(
      child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 40),
          children: [
            Row(
              children: [
                CircleButton(
                    icon: Icons.arrow_back,
                    size: 44,
                    tooltip: 'Back',
                    onPressed: () => Navigator.pop(context)),
                const SizedBox(width: 14),
                Text('Settings', style: fredoka(28, FontWeight.w700, c.text)),
              ],
            ),
            const SizedBox(height: 20),
            _card(c, 'Appearance', [_appearance(c)]),
            const SizedBox(height: 16),
            _card(c, 'Video', _video(c)),
            const SizedBox(height: 16),
            _card(c, 'Gameplay', _gameplay(c)),
            const SizedBox(height: 16),
            _card(c, 'Cloud saves', _cloudSaves(c)),
            const SizedBox(height: 16),
            _card(c, 'System', _system(c)),
          ],
        ),
    );
  }

  Widget _card(AppColors c, String title, List<Widget> children) => SurfaceCard(
        radius: 24,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: fredoka(18, FontWeight.w600, c.text)),
            const SizedBox(height: 12),
            ...children,
            const SizedBox(height: 8),
          ],
        ),
      );

  // --- Appearance -----------------------------------------------------------

  Widget _appearance(AppColors c) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Theme', style: nunito(14, FontWeight.w800, c.secondary)),
          const SizedBox(height: 8),
          _themeSegmented(c),
          const SizedBox(height: 18),
          Text('Accent colour', style: nunito(14, FontWeight.w800, c.secondary)),
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            runSpacing: 12,
            children: [for (final a in Accent.values) _accentCircle(c, a)],
          ),
          const SizedBox(height: 18),
          _preview(c),
        ],
      );

  Widget _themeSegmented(AppColors c) {
    Widget seg(String label, AppThemeMode mode) {
      final selected = s.themeMode == mode;
      return Expanded(
        child: GestureDetector(
          onTap: selected ? null : () => _change(() => s.themeMode = mode),
          child: Container(
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? c.accent : Colors.transparent,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(label,
                style: fredoka(15, FontWeight.w600, selected ? Colors.black : c.text)),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
          color: c.surface2, borderRadius: BorderRadius.circular(24)),
      child: Row(children: [seg('Dark', AppThemeMode.dark), seg('Light', AppThemeMode.light)]),
    );
  }

  Widget _accentCircle(AppColors c, Accent accent) {
    final selected = s.accent == accent;
    return Column(
      children: [
        GestureDetector(
          onTap: () => _change(() => s.accent = accent),
          child: SizedBox(
            width: 58,
            height: 58,
            child: Center(
              child: Container(
                // 3px ring in the text colour, 3px offset, when selected.
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                      color: selected ? c.text : Colors.transparent, width: 3),
                ),
                padding: const EdgeInsets.all(3),
                child: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: accent.main),
                  child: selected
                      ? const Icon(Icons.check, color: Colors.black, size: 24)
                      : null,
                ),
              ),
            ),
          ),
        ),
        SizedBox(
          width: 60,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(accent.label, style: nunito(12, FontWeight.w700, c.secondary)),
          ),
        ),
      ],
    );
  }

  // Live preview: a mini Jump-back-in card + small A/B buttons.
  Widget _preview(AppColors c) => Row(
        children: [
          Expanded(
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                  color: c.accent, borderRadius: BorderRadius.circular(18)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Jump back in',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: fredoka(13, FontWeight.w600, Colors.black)),
                  const SizedBox(height: 8),
                  Container(
                    height: 34,
                    decoration: BoxDecoration(
                        color: Colors.black, borderRadius: BorderRadius.circular(10)),
                    alignment: Alignment.center,
                    child: Text('Play',
                        style: fredoka(13, FontWeight.w600, c.accent)),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 14),
          _previewButton('A', c.accent),
          const SizedBox(width: 10),
          _previewButton('B', c.tint),
        ],
      );

  Widget _previewButton(String label, Color fill) => Container(
        width: 42,
        height: 42,
        decoration: BoxDecoration(shape: BoxShape.circle, color: fill),
        alignment: Alignment.center,
        child: Text(label, style: fredoka(18, FontWeight.w700, Colors.black)),
      );

  // --- Gameplay -------------------------------------------------------------

  // --- Video ----------------------------------------------------------------

  List<Widget> _video(AppColors c) {
    final preview = _previewImage;
    return [
      if (preview != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: AspectRatio(
              aspectRatio: 3 / 2,
              child: LayoutBuilder(builder: (ctx, cons) {
                // Place the frame exactly like the game does, so toggling
                // Fit/Integer shows the real difference (Integer = exact
                // multiple, centred with black bars).
                final box = Size(cons.maxWidth, cons.maxHeight);
                final dpr = MediaQuery.of(ctx).devicePixelRatio;
                final dst = videoDrawRect(Offset.zero & box, dpr, s.videoScaling);
                return ColoredBox(
                  color: Colors.black,
                  child: Stack(children: [
                    Positioned.fromRect(
                      rect: dst,
                      child: CustomPaint(
                        painter: GameScreenPainter(
                          image: preview,
                          filter: s.videoFilter,
                          intensity: s.filterIntensity,
                          colorCorrection: s.colorCorrection,
                          shaders: _videoShaders,
                        ),
                      ),
                    ),
                  ]),
                );
              }),
            ),
          ),
        ),
      _sectionLabel(c, 'Scaling'),
      _chips<VideoScaling>(c, VideoScaling.values, s.videoScaling,
          (v) => v.label, (v) => _change(() => s.videoScaling = v)),
      const SizedBox(height: 14),
      _sectionLabel(c, 'Filter'),
      _chips<VideoFilter>(c, VideoFilter.values, s.videoFilter,
          (v) => v.label, (v) => _change(() => s.videoFilter = v)),
      if (s.videoFilter.usesIntensity)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(children: [
            Text('Intensity', style: nunito(14, FontWeight.w700, c.secondary)),
            Expanded(
              child: Slider(
                value: s.filterIntensity,
                onChanged: (v) => _change(() => s.filterIntensity = v),
              ),
            ),
          ]),
        ),
      const SizedBox(height: 4),
      _switchRow(c, 'GBA colour correction', s.colorCorrection,
          (v) => _change(() => s.colorCorrection = v)),
    ];
  }

  Widget _sectionLabel(AppColors c, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(text, style: nunito(14, FontWeight.w800, c.secondary)),
      );

  Widget _chips<T>(AppColors c, List<T> values, T selected,
          String Function(T) label, ValueChanged<T> onPick) =>
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final v in values)
            ChoiceChip(
              label: Text(label(v)),
              selected: v == selected,
              onSelected: (_) => onPick(v),
              showCheckmark: false,
              labelStyle:
                  nunito(14, FontWeight.w700, v == selected ? Colors.black : c.text),
              selectedColor: c.accent,
              backgroundColor: c.surface2,
              side: BorderSide.none,
            ),
        ],
      );

  // --- Cloud saves ----------------------------------------------------------

  List<Widget> _cloudSaves(AppColors c) {
    final cloud = widget.cloud;
    if (!cloud.isSignedIn) {
      return [
        Text(
          'Off — your saves stay on this device. Sign in to back up saves, '
          'states and cheats to a private folder in your Google Drive (never '
          'your ROMs), and restore them on another device.',
          style: nunito(14, FontWeight.w600, c.secondary),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _cloudBusy ? null : _cloudSignIn,
          icon: const Icon(Icons.cloud_outlined),
          label: const Text('Sign in with Google'),
        ),
        if (_cloudStatus != null) ...[const SizedBox(height: 8), _cloudStatusText(c)],
      ];
    }
    return [
      Text('Signed in as ${cloud.accountLabel ?? ''}',
          style: nunito(15, FontWeight.w700, c.text)),
      const SizedBox(height: 4),
      _tapRow(c, 'Sync now', _cloudBusy ? 'Syncing…' : 'Back up + restore',
          _cloudBusy ? () {} : _cloudSync),
      _tapRow(c, 'Sign out', 'Keeps local data', _cloudBusy ? () {} : _cloudSignOut),
      _tapRow(c, 'Delete cloud data', 'Remove the Drive backup',
          _cloudBusy ? () {} : _cloudDelete),
      if (_cloudStatus != null) ...[const SizedBox(height: 4), _cloudStatusText(c)],
    ];
  }

  Widget _cloudStatusText(AppColors c) =>
      Text(_cloudStatus!, style: nunito(13, FontWeight.w600, c.secondary));

  Future<void> _runSync() async {
    final r = await widget.cloud.syncNow();
    _cloudStatus = switch (r.status) {
      SyncStatus.ok => 'Synced — ${r.uploaded} up, ${r.downloaded} down'
          '${r.conflicts > 0 ? ', ${r.conflicts} conflict(s)' : ''}',
      SyncStatus.offline => 'Offline — will sync when you’re back online',
      SyncStatus.notSignedIn => 'Not signed in',
    };
  }

  Future<void> _cloudSignIn() async {
    setState(() => _cloudBusy = true);
    try {
      await widget.cloud.signIn();
      await _runSync();
    } catch (_) {
      _cloudStatus = 'Sign-in failed or cancelled';
    } finally {
      if (mounted) setState(() => _cloudBusy = false);
    }
  }

  Future<void> _cloudSync() async {
    setState(() => _cloudBusy = true);
    try {
      await _runSync();
    } finally {
      if (mounted) setState(() => _cloudBusy = false);
    }
  }

  Future<void> _cloudSignOut() async {
    await widget.cloud.signOut();
    if (mounted) setState(() => _cloudStatus = null);
  }

  Future<void> _cloudDelete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete cloud data?'),
        content: const Text('Removes the backup from your Google Drive. Your '
            'local saves stay on this device.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _cloudBusy = true);
    try {
      await widget.cloud.deleteCloudData();
      _cloudStatus = 'Cloud data deleted';
    } catch (_) {
      _cloudStatus = 'Could not delete cloud data';
    } finally {
      if (mounted) setState(() => _cloudBusy = false);
    }
  }

  List<Widget> _gameplay(AppColors c) => [
        _switchRow(c, 'Hide system bars', s.hideSystemBars,
            (v) => _change(() => s.hideSystemBars = v)),
        _switchRow(c, 'Rumble', s.rumble, (v) => _change(() => s.rumble = v)),
        _switchRow(c, 'Vibrate on button press', s.haptics,
            (v) => _change(() => s.haptics = v)),
        _switchRow(c, 'Show speed', s.showSpeed,
            (v) => _change(() => s.showSpeed = v)),
        _tapRow(c, 'Fast-forward speed', FfSpeed.values[s.ffSpeedIndex].label,
            _pickSpeed),
        _tapRow(c, 'Controllers', 'Map buttons', () {
          Navigator.pop(context);
          widget.onControls();
        }),
      ];

  Widget _switchRow(AppColors c, String title, bool value, ValueChanged<bool> onChanged) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Expanded(child: Text(title, style: nunito(15, FontWeight.w700, c.text))),
            Switch(
              value: value,
              onChanged: onChanged,
              activeThumbColor: Colors.black,
              activeTrackColor: c.accent,
            ),
          ],
        ),
      );

  Widget _tapRow(AppColors c, String title, String value, VoidCallback onTap) =>
      InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: nunito(15, FontWeight.w700, c.text)),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: nunito(14, FontWeight.w700, c.secondary)),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right, color: c.secondary),
            ],
          ),
        ),
      );

  Future<void> _pickSpeed() async {
    final c = context.c;
    final picked = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: c.surface,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text('Fast-forward speed',
                  style: fredoka(18, FontWeight.w600, c.text)),
            ),
            for (final sp in FfSpeed.values)
              ListTile(
                title: Text(sp.label, style: nunito(16, FontWeight.w700, c.text)),
                trailing: s.ffSpeedIndex == sp.index
                    ? Icon(Icons.check, color: c.accentText)
                    : null,
                onTap: () => Navigator.pop(context, sp.index),
              ),
          ],
        ),
      ),
    );
    if (picked != null) _change(() => s.ffSpeedIndex = picked);
  }

  // --- System ---------------------------------------------------------------

  List<Widget> _system(AppColors c) => [
        _tapRow(
          c,
          'BIOS',
          widget.library.hasBios() ? 'Official BIOS installed' : 'Built-in',
          () async {
            await Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => BiosScreen(library: widget.library)));
            setState(() {}); // refresh the status line
          },
        ),
        _tapRow(
          c,
          'Link test',
          'Measure Wi-Fi latency to another phone (debug)',
          () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const LinkTestScreen())),
        ),
        _tapRow(c, 'About', widget.version, () => widget.onAbout()),
      ];
}

/// The optional official BIOS. Without one the emulator uses mGBA's built-in
/// high-level BIOS, which runs the vast majority of games. We never bundle one.
class BiosScreen extends StatefulWidget {
  const BiosScreen({super.key, required this.library});
  final GameLibrary library;

  @override
  State<BiosScreen> createState() => _BiosScreenState();
}

class _BiosScreenState extends State<BiosScreen> {
  bool get _hasBios => widget.library.hasBios();

  void _snack(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _importBios() async {
    final result = await FilePicker.platform.pickFiles(type: FileType.any);
    final path = result?.files.single.path;
    if (path == null) return;
    final outcome = await widget.library.importBios(path);
    if (!mounted) return;
    setState(() {});
    _snack(switch (outcome) {
      BiosResult.ok => 'Official BIOS installed',
      BiosResult.wrongSize => 'That file isn’t 16 KB — not a GBA BIOS',
      BiosResult.wrongChecksum => 'That file doesn’t match the official GBA BIOS',
      BiosResult.ioError => 'Could not read that file',
    });
  }

  Future<void> _removeBios() async {
    await widget.library.removeBios();
    if (!mounted) return;
    setState(() {});
    _snack('Reverted to the built-in HLE BIOS');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return ScrimmedScaffold(
      child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 40),
          children: [
            Row(
              children: [
                CircleButton(
                    icon: Icons.arrow_back,
                    size: 44,
                    onPressed: () => Navigator.pop(context)),
                const SizedBox(width: 14),
                Text('BIOS', style: fredoka(28, FontWeight.w700, c.text)),
              ],
            ),
            const SizedBox(height: 20),
            SurfaceCard(
              radius: 24,
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(_hasBios ? Icons.verified_outlined : Icons.memory,
                          color: c.accentText),
                      const SizedBox(width: 10),
                      Text(
                          _hasBios ? 'Official BIOS installed' : 'Using built-in HLE BIOS',
                          style: fredoka(16, FontWeight.w600, c.text)),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _hasBios
                        ? 'Games run with the real GBA BIOS.'
                        : 'Works for almost every game. Import a real gba_bios.bin '
                            'for maximum accuracy.',
                    style: nunito(14, FontWeight.w700, c.secondary),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                            backgroundColor: c.accent, foregroundColor: Colors.black),
                        onPressed: _importBios,
                        icon: const Icon(Icons.file_open_outlined),
                        label: Text(_hasBios ? 'Replace BIOS' : 'Import BIOS'),
                      ),
                      const SizedBox(width: 12),
                      if (_hasBios)
                        TextButton(
                            onPressed: _removeBios,
                            child: Text('Remove',
                                style: nunito(14, FontWeight.w800, c.accentText))),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Must be a 16 KB dump of the official GBA BIOS. This app never '
                    'includes one — dump it from your own device.',
                    style: nunito(12, FontWeight.w700, c.secondary),
                  ),
                ],
              ),
            ),
          ],
        ),
    );
  }
}
