import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import 'cloud/cloud_manager.dart';
import 'cloud/cloud_sync.dart' show ConflictChoice;
import 'emulator/game_library.dart';
import 'emulator/gba_core.dart';
import 'emulator/save_backup.dart';
import 'emulator/save_states.dart';
import 'input/controller_mappings.dart';
import 'ui/cloud_dialogs.dart';
import 'ui/controller_mapping_screen.dart';
import 'ui/emulator_screen.dart';
import 'ui/gamepad_layout.dart';
import 'ui/linked_emulator_screen.dart';
import 'ui/together_debug_screen.dart';
import 'ui/relative_time.dart';
import 'ui/settings_screen.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';

/// Product name. Shown in the header, the task switcher and the About page.
/// The Android launcher icon uses the shorter "Pocket" (see AndroidManifest).
const String appName = 'Pocket — GBA Emulator';

/// Keep in sync with pubspec `version`.
const String appVersion = 'v0.6.1';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Surface the bundled third-party licences on the About page: mGBA (MPL-2.0)
  // and the Fredoka / Nunito fonts (SIL OFL).
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(
        const ['mGBA'], await rootBundle.loadString('native/third_party/mgba/LICENSE'));
    for (final font in const ['Fredoka', 'Nunito']) {
      yield LicenseEntryWithLineBreaks(
          [font], await rootBundle.loadString('assets/fonts/$font-OFL.txt'));
    }
  });
  runApp(const GbaApp());
}

/// Owns the single [LayoutSettings] so the theme (mode + accent) and other
/// shared settings apply live across the whole app without a restart.
class GbaApp extends StatefulWidget {
  const GbaApp({super.key});

  @override
  State<GbaApp> createState() => _GbaAppState();
}

class _GbaAppState extends State<GbaApp> {
  final LayoutRepository _repo = LayoutRepository(FileLayoutStore());
  LayoutSettings _settings = LayoutSettings.defaults();

  // Cloud saves (M5): off until the user signs in. Conflicts are resolved via a
  // dialog shown through the app's navigator.
  final CloudManager _cloud = CloudManager();
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    _repo.load().then((s) {
      if (mounted) setState(() => _settings = s);
    });
    _cloud.conflictResolver = (c) {
      final ctx = _navKey.currentContext;
      return ctx != null ? showCloudConflict(ctx, c) : Future.value(ConflictChoice.keepDevice);
    };
    // Restore a prior session and sync on launch (no-op if signed out/offline).
    _cloud.restore().then((_) {
      if (_cloud.isSignedIn) _cloud.syncNow();
    });
  }

  /// Settings changed in-app (e.g. theme/accent): persist + rebuild live.
  void _saveSettings() {
    _repo.save(_settings);
    setState(() {});
  }

  /// Re-read from disk after a game closes, to pick up in-game changes
  /// (haptics, fast-forward speed, custom layouts) without clobbering them.
  Future<void> _reloadSettings() async {
    final s = await _repo.load();
    if (mounted) setState(() => _settings = s);
    // Sync when leaving a game (queued/ignored if signed out or offline).
    if (_cloud.isSignedIn) _cloud.syncNow();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: appName,
      navigatorKey: _navKey,
      theme: buildTheme(AppThemeMode.light, _settings.accent),
      darkTheme: buildTheme(AppThemeMode.dark, _settings.accent),
      themeMode: _settings.themeMode.isDark ? ThemeMode.dark : ThemeMode.light,
      home: LibraryScreen(
        settings: _settings,
        repo: _repo,
        cloud: _cloud,
        onSettingsChanged: _saveSettings,
        onReturnFromGame: _reloadSettings,
      ),
    );
  }
}

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({
    super.key,
    required this.settings,
    required this.repo,
    required this.cloud,
    required this.onSettingsChanged,
    required this.onReturnFromGame,
    this.launchOverride,
    this.linkLaunchOverride,
  });

  final LayoutSettings settings;
  final LayoutRepository repo;
  final CloudManager cloud;
  final VoidCallback onSettingsChanged;
  final Future<void> Function() onReturnFromGame;

  /// Test seam: when set, launches call this instead of opening the emulator.
  final Future<void> Function(GameFiles game, {required bool resume})? launchOverride;

  /// Test seam: when set, a link session calls this instead of opening the
  /// linked emulator screen.
  final Future<void> Function(GameFiles a, GameFiles b)? linkLaunchOverride;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  GameLibrary? _library;
  List<GameFiles> _games = const [];
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() => _query = _search.text));
    _refresh();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final library = _library ??= await GameLibrary.open();
    final games = await library.list();
    if (mounted) setState(() => _games = games);
  }

  Future<void> _import() async {
    // FileType.any: many Android pickers don't know the .gba MIME type,
    // so filtering by extension would hide the files.
    final result = await FilePicker.platform.pickFiles(type: FileType.any);
    final path = result?.files.single.path;
    if (path == null) return;
    if (!path.toLowerCase().endsWith('.gba')) {
      if (mounted) _snack('Pick a .gba file');
      return;
    }
    final res = await _library!.import(path);
    await _refresh();
    if (!mounted) return;
    switch (res.status) {
      case ImportStatus.added:
        _play(res.game);
      case ImportStatus.reattached:
        _snack('Found your saves for “${res.game.name}”');
        _play(res.game);
      case ImportStatus.duplicate:
        final replace = await _confirm(
          'Already in your library',
          '“${res.game.name}” is already here. Replace the stored ROM file with '
              'this copy? Your saves and states are kept either way.',
          'Replace',
        );
        if (replace) await _library!.replaceStoredRom(res.game, path);
        if (mounted) _play(res.game);
    }
  }

  /// Applies an IPS/UPS/BPS romhack / translation patch to [game], adding the
  /// patched result to the library as its own entry (own save, states, cheats).
  Future<void> _applyPatch(GameFiles game) async {
    final result = await FilePicker.platform.pickFiles(type: FileType.any);
    final path = result?.files.single.path;
    if (path == null) return;
    final lower = path.toLowerCase();
    if (!lower.endsWith('.ips') && !lower.endsWith('.ups') && !lower.endsWith('.bps')) {
      _snack('Pick an .ips, .ups or .bps patch file');
      return;
    }
    // IPS carries no checksum, so we can't tell if it matches this ROM.
    if (lower.endsWith('.ips') && !await _confirmIpsPatch()) return;

    final patched = await _library!.applyPatch(game, path);
    if (!mounted) return;
    await _refresh();
    if (!mounted) return;
    _snack(switch (patched.result) {
      PatchResult.ok => patched.duplicate
          ? '“${patched.game!.name}” is already in your library'
          : 'Created “${patched.game!.name}” — tap it to play',
      PatchResult.mismatch =>
        'This patch is for a different version of the game.',
      PatchResult.failed =>
        'Couldn’t apply that patch to ${game.name} — is the file valid?',
    });
  }

  /// A heads-up before applying an IPS patch (it has no base-ROM checksum).
  Future<bool> _confirmIpsPatch() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Apply IPS patch?'),
        content: const Text(
          'IPS patches can’t check the base ROM. Make sure it’s the version '
          'the patch was made for.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Apply')),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _renameGame(GameFiles game) async {
    final controller = TextEditingController(text: game.name);
    final input = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename game'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(labelText: 'Name'),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('Rename')),
        ],
      ),
    );
    controller.dispose();
    if (input == null) return;
    final renamed = await _library!.rename(game, input);
    await _refresh();
    if (!mounted) return;
    _snack(renamed == null
        ? 'Couldn’t rename — the name is empty or already in use'
        : 'Renamed to “${renamed.name}”');
  }

  Future<void> _deleteGame(GameFiles game) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete “${game.name}”?'),
        content: const Text(
          'This removes the ROM and its battery save, save states and cheats. '
          'This can’t be undone.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _library!.delete(game);
    await _refresh();
    if (mounted) _snack('Deleted “${game.name}”');
  }

  Future<void> _exportSave(GameFiles game) async {
    if (!await game.save.exists()) {
      if (mounted) _snack('No battery save yet for ${game.name}');
      return;
    }
    final bytes = await game.save.readAsBytes();
    final saved = await FilePicker.platform.saveFile(
      dialogTitle: 'Export save',
      fileName: '${game.name}.sav',
      bytes: bytes,
    );
    if (mounted) _snack(saved == null ? 'Export cancelled' : 'Save exported');
  }

  Future<void> _importSave(GameFiles game) async {
    final result = await FilePicker.platform.pickFiles(type: FileType.any);
    final path = result?.files.single.path;
    if (path == null) return;
    if (await game.save.exists()) {
      final ok = await _confirm(
        'Replace save for “${game.name}”?',
        'This overwrites the current battery save. Save states aren’t affected.',
        'Replace',
      );
      if (!ok) return;
    }
    try {
      final bytes = await File(path).readAsBytes();
      await game.save.parent.create(recursive: true);
      await game.save.writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      // Boot the game from the title screen so the freshly imported battery
      // save takes effect (Resume would load the auto-state instead).
      _play(game, resume: false);
    } catch (_) {
      if (mounted) _snack('Could not import that save file');
    }
  }

  // M4: restore a battery save from a backup (made before each link session).
  // Safe here — the game isn't running against the save from the library.
  Future<void> _restoreBackup(GameFiles game) async {
    final store = await SaveBackupStore.open();
    final backups = await store.list(game.id);
    if (!mounted) return;
    if (backups.isEmpty) {
      _snack('No save backups yet for “${game.name}”. One is made before each link session.');
      return;
    }
    final chosen = await showModalBottomSheet<SaveBackup>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text('Restore save backup — ${game.name}',
                  style: Theme.of(ctx).textTheme.titleMedium),
            ),
            for (final b in backups)
              ListTile(
                leading: const Icon(Icons.restore_outlined),
                title: Text(_fmtBackupTime(b.createdAt)),
                subtitle: b.label.isEmpty ? null : Text(b.label),
                onTap: () => Navigator.pop(ctx, b),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    final ok = await _confirm(
      'Restore this backup?',
      'This replaces the current battery save for “${game.name}” with the backup '
      'from ${_fmtBackupTime(chosen.createdAt)}. The game will restart from the title screen.',
      'Restore',
    );
    if (!ok) return;
    try {
      await store.restore(chosen, game.save);
      if (!mounted) return;
      _play(game, resume: false); // boot fresh so the restored battery save loads
    } catch (_) {
      if (mounted) _snack('Could not restore that backup');
    }
  }

  static String _fmtBackupTime(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  Future<bool> _confirm(String title, String body, String confirmLabel) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(confirmLabel)),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _openSettings() async {
    if (_library == null) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SettingsScreen(
        library: _library!,
        cloud: widget.cloud,
        settings: widget.settings,
        onChanged: widget.onSettingsChanged,
        onAbout: _showAbout,
        onControls: _openControls,
        version: appVersion,
      ),
    ));
    await _refresh();
  }

  void _showAbout() {
    showLicensePage(
      context: context,
      applicationName: appName,
      applicationVersion: appVersion,
      applicationLegalese: 'by White Bull Studio\n\n'
          'Built on the mGBA emulator core, used under the '
          'Mozilla Public License 2.0.\n'
          'mGBA source: https://github.com/mgba-emu/mgba\n\n'
          'Fonts: Fredoka and Nunito, under the SIL Open Font License.\n\n'
          'See the licences below for full terms.',
    );
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _openControls() async {
    final mappings = ControllerMappings(FileMappingStore());
    await mappings.load();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ControllerMappingScreen(mappings: mappings),
      ),
    );
  }

  Future<void> _play(GameFiles game, {bool resume = false}) async {
    if (widget.launchOverride != null) {
      await widget.launchOverride!(game, resume: resume);
      return;
    }
    final started = DateTime.now();
    // The emulator screen returns a GameFiles when the player chose in-game "Play with a friend" —
    // it exits the game so we can open Together for it here (clean handoff, no two live cores).
    final linkWith = await Navigator.of(context).push<GameFiles>(MaterialPageRoute<GameFiles>(
      builder: (_) => EmulatorScreen(game: game, resume: resume),
    ));
    // Record the session: last-played = now, add elapsed to play time.
    await _library?.recordPlay(game, DateTime.now().difference(started));
    await widget.onReturnFromGame(); // pick up in-game setting changes
    await _refresh();
    if (linkWith != null && mounted) await _playTogetherSameGame(linkWith);
  }

  // --- link cable (v2.0 M1) --------------------------------------------------

  // Together with a friend using the SAME game on both phones (each player brings only their own
  // copy). The engine runs two instances of the one ROM (console A = this player's save, console B
  // = the partner's, synced at connect); full speed, Wi-Fi or Bluetooth. Loses cross-version
  // trades, but needs only one game per player. (Cross-version = "Link with another game…".)
  Future<void> _playTogetherSameGame(GameFiles game) async {
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => TogetherLauncher(gameA: game, gameB: game, sameGame: true),
    ));
    // A Together session writes the updated BATTERY save. Any auto-savestate is now stale (pre-
    // session memory) and would both hide the change and overwrite it on the next in-game save —
    // so invalidate it; the next launch boots fresh from the updated battery save.
    try {
      final auto = game.states.stateFile(SaveStateManager.autoSlot);
      if (await auto.exists()) await auto.delete();
    } catch (_) {/* best effort */}
    await widget.onReturnFromGame();
    await _refresh();
  }

  Future<void> _playLinked(GameFiles a, GameFiles b) async {
    if (widget.linkLaunchOverride != null) {
      await widget.linkLaunchOverride!(a, b);
      return;
    }
    // Choose how to link: "together" over Wi-Fi on two devices (v2.2 — trade/battle with a
    // friend, each phone runs both games and syncs inputs), or the local two-games-on-one-phone
    // link. Together is the headline option.
    if (!mounted) return;
    final mode = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Link play'),
        content: Text(
            'Link together — play on two devices (Wi-Fi or Bluetooth) to trade or battle with a '
            'friend. Each phone runs both games; the host plays ${a.name}, the friend plays '
            '${b.name}.\n\n'
            'Same device — run both games here on one screen.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, 'local'),
              child: const Text('Same device')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, 'together'),
              child: const Text('Link together')),
        ],
      ),
    );
    if (mode == null || !mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => mode == 'together'
          ? TogetherLauncher(gameA: a, gameB: b)
          : LinkedEmulatorScreen(gameA: a, gameB: b),
    ));
    await widget.onReturnFromGame();
    await _refresh();
  }

  /// Picks two different games to link. [first] pre-seeds game 1 (from a row's
  /// "Link with another game…"); otherwise the user picks both. The two must be
  /// different library entries — two instances can't share one battery save.
  Future<void> _linkTwoGames({GameFiles? first}) async {
    if (_games.length < 2) {
      _snack('Add a second game to link two together.');
      return;
    }
    final a = first ?? await _pickGame(title: 'Link — choose the first game');
    if (a == null || !mounted) return;
    final b = await _pickGame(
      title: 'Link “${a.name}” with…',
      exclude: a,
      note: 'Pick a different game — two copies of the same game can’t link '
          '(they would share one battery save).',
    );
    if (b == null || !mounted) return;
    if (b.id == a.id) {
      _snack('Those are the same game — pick two different games to link.');
      return;
    }
    await _playLinked(a, b);
  }

  /// A modal list of library games to choose from, excluding [exclude] (by id).
  /// Returns the chosen game, or null if dismissed.
  Future<GameFiles?> _pickGame(
      {required String title, GameFiles? exclude, String? note}) {
    final c = context.c;
    final choices = [for (final g in _games) if (g.id != exclude?.id) g];
    // Only one possible pick (e.g. the second game of a two-game library): skip
    // the sheet and return it directly — nothing to choose between.
    if (choices.length == 1) return Future.value(choices.first);
    return showModalBottomSheet<GameFiles>(
      context: context,
      backgroundColor: c.surface,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: Row(children: [
              Icon(Icons.cable, color: c.accent),
              const SizedBox(width: 10),
              Expanded(
                  child: Text(title, style: fredoka(18, FontWeight.w700, c.text))),
            ]),
          ),
          if (note != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(note, style: nunito(13, FontWeight.w600, c.secondary)),
            ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final g in choices)
                  ListTile(
                    leading:
                        Icon(Icons.videogame_asset_outlined, color: c.secondary),
                    title: Text(g.name, style: nunito(15, FontWeight.w700, c.text)),
                    onTap: () => Navigator.pop(context, g),
                  ),
              ],
            ),
          ),
          // Reserve space for the Android nav bar: the inner SafeArea /
          // viewPadding report a 0 bottom inset in this modal context, so without
          // a fixed margin the last list item sits under the nav bar's touch
          // zone and can't be tapped.
          SizedBox(height: 56 + MediaQuery.of(context).viewPadding.bottom),
        ]),
      ),
    );
  }

  // Resume loads the auto-save state; Start boots from the title screen (no
  // state; the battery .sav still carries in-game progress).
  Future<void> _resume(GameFiles game) => _play(game, resume: true);

  Future<void> _start(GameFiles game) async {
    if (game.states.hasAutoSave()) {
      final ok = await _confirm(
        'Start from the title screen?',
        'Your quick-resume point will be replaced when you leave the game.',
        'Start',
      );
      if (!ok) return;
    }
    await _play(game, resume: false);
  }

  // Tapping a row resumes if there's an auto state, else starts (no confirm
  // needed — there's no resume point to replace).
  void _rowTap(GameFiles game) =>
      game.states.hasAutoSave() ? _resume(game) : _play(game, resume: false);

  // The most recently played time: the index's last-played if we have it, else
  // the newest save-state, else the ROM's mtime.
  DateTime _lastPlayed(GameFiles g) {
    if (g.lastPlayed != null) return g.lastPlayed!;
    DateTime? at;
    for (final slot in SaveStateManager.slotOrder) {
      final s = g.states.stateFile(slot);
      if (s.existsSync()) {
        final m = s.lastModifiedSync();
        if (at == null || m.isAfter(at)) at = m;
      }
    }
    return at ?? g.rom.lastModifiedSync();
  }

  File? _latestThumb(GameFiles g) {
    File? best;
    DateTime? at;
    for (final slot in SaveStateManager.slotOrder) {
      final t = g.states.thumbnailFile(slot);
      if (t.existsSync()) {
        final m = t.lastModifiedSync();
        if (at == null || m.isAfter(at)) {
          best = t;
          at = m;
        }
      }
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final games = searchGames(_games, _query);
    final jump = _query.isEmpty ? jumpBackInGame(_games) : null;
    return ScrimmedScaffold(
      floatingActionButton: _addGameFab(c),
      child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 110),
          children: [
            _header(c),
            const SizedBox(height: 18),
            _searchField(c),
            if (jump != null) ...[
              const SizedBox(height: 20),
              _jumpBackCard(c, jump),
            ],
            const SizedBox(height: 24),
            if (_games.isNotEmpty)
              Text('Your games', style: fredoka(20, FontWeight.w600, c.text)),
            const SizedBox(height: 12),
            if (_games.isEmpty)
              _emptyLibrary(c)
            else if (games.isEmpty)
              _noResults(c)
            else
              for (final g in games)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _gameRow(c, g),
                ),
          ],
        ),
    );
  }

  Widget _header(AppColors c) => Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Hey, ready to play?', style: nunito(15, FontWeight.w700, c.secondary)),
                const SizedBox(height: 2),
                // Long product name: wrap to at most two lines (never overflow)
                // on a 320 dp screen at large text scales.
                Text(appName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: fredoka(30, FontWeight.w700, c.text)),
              ],
            ),
          ),
          if (_games.length >= 2)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: CircleButton(
                  key: const Key('linkTwoGames'),
                  icon: Icons.cable,
                  tooltip: 'Link two games on this phone (full speed)',
                  onPressed: () => _linkTwoGames()),
            ),
          CircleButton(
              icon: Icons.settings_outlined, tooltip: 'Settings', onPressed: _openSettings),
        ],
      );

  Widget _searchField(AppColors c) => Container(
        height: 52,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(26),
          border: c.dark ? null : Border.all(color: c.border),
        ),
        child: Row(
          children: [
            Icon(Icons.search, color: c.secondary, size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: TextField(
                controller: _search,
                style: nunito(15, FontWeight.w700, c.text),
                cursorColor: c.accent,
                decoration: InputDecoration(
                  isCollapsed: true,
                  border: InputBorder.none,
                  hintText: 'Search your games',
                  hintStyle: nunito(15, FontWeight.w700, c.secondary),
                ),
              ),
            ),
            if (_query.isNotEmpty)
              GestureDetector(
                onTap: _search.clear,
                child: Icon(Icons.close, color: c.secondary, size: 20),
              ),
          ],
        ),
      );

  Widget _jumpBackCard(AppColors c, GameFiles game) {
    final thumb = game.states.thumbnailFile(SaveStateManager.autoSlot);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.accent,
        borderRadius: BorderRadius.circular(28),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Jump back in',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: fredoka(17, FontWeight.w600, Colors.black)),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                    color: Colors.black, borderRadius: BorderRadius.circular(20)),
                child: Text(relativeTime(_lastPlayed(game)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: nunito(12, FontWeight.w800, c.accent)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _jumpThumb(c, thumb),
          const SizedBox(height: 12),
          Text(game.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: fredoka(22, FontWeight.w700, Colors.black)),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _pillButton(
                  fill: Colors.black,
                  labelColor: Colors.white,
                  icon: Icons.play_arrow_rounded,
                  iconColor: c.accent,
                  label: 'Resume',
                  onTap: () => _resume(game),
                ),
              ),
              const SizedBox(width: 10),
              _pillButton(
                fill: Colors.transparent,
                labelColor: Colors.black,
                borderColor: Colors.black,
                label: 'Start',
                onTap: () => _start(game),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // A 3:2 thumbnail box at the card's full inner width. On short screens the
  // ideal 3:2 height would push the card past the first screen, so cap it and
  // letterbox the image against a tint of the accent card (never black bars).
  Widget _jumpThumb(AppColors c, File thumb) {
    final maxH = MediaQuery.sizeOf(context).height * 0.24;
    final bars = Color.alphaBlend(Colors.black.withValues(alpha: 0.22), c.accent);
    return LayoutBuilder(builder: (ctx, cons) {
      final w = cons.maxWidth;
      final h = math.min(w * 2 / 3, maxH);
      return ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Container(
          width: w,
          height: h,
          color: bars,
          child: thumb.existsSync()
              ? Image.file(thumb,
                  key: ValueKey(thumb.lastModifiedSync()),
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.none,
                  gaplessPlayback: true)
              : Icon(Icons.videogame_asset, color: Colors.black.withValues(alpha: 0.35)),
        ),
      );
    });
  }

  // A stadium button sized to its content (icon + label), ≥48dp tall, that
  // scales its label down rather than overflowing at large text sizes.
  Widget _pillButton({
    required Color fill,
    required Color labelColor,
    required String label,
    required VoidCallback onTap,
    IconData? icon,
    Color? iconColor,
    Color? borderColor,
  }) =>
      Material(
        color: fill,
        clipBehavior: Clip.antiAlias,
        shape: StadiumBorder(
            side: borderColor != null
                ? BorderSide(color: borderColor, width: 2)
                : BorderSide.none),
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SizedBox(
              height: 52,
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (icon != null) ...[
                        Icon(icon, color: iconColor ?? labelColor, size: 22),
                        const SizedBox(width: 6),
                      ],
                      Text(label, style: fredoka(16, FontWeight.w600, labelColor)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Widget _gameRow(AppColors c, GameFiles game) {
    final thumb = _latestThumb(game);
    return SurfaceCard(
      radius: 22,
      onTap: () => _rowTap(game),
      padding: const EdgeInsets.all(10),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Container(
              width: 60,
              height: 40, // 3:2, matching the GBA frame — no stretch or bars
              color: Colors.black,
              child: thumb != null
                  ? Image.file(thumb,
                      key: ValueKey(thumb.lastModifiedSync()),
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.none,
                      gaplessPlayback: true)
                  : Icon(Icons.videogame_asset_outlined,
                      size: 20, color: c.secondary),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(game.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: fredoka(17, FontWeight.w600, c.text)),
                    ),
                    if (game.isPatched) ...[
                      const SizedBox(width: 8),
                      _patchedChip(c),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text('Played ${relativeTime(_lastPlayed(game))}',
                    style: nunito(13, FontWeight.w700, c.secondary)),
              ],
            ),
          ),
          _gameMenu(game),
        ],
      ),
    );
  }

  // Patched: tinted pill. Dark uses an accent-tinted fill with accent text;
  // light uses the soft tint fill with near-black text (keeps AA contrast).
  Widget _patchedChip(AppColors c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: c.dark ? c.accent.withValues(alpha: 0.18) : c.tint,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text('Patched',
            style: fredoka(11, FontWeight.w600, c.dark ? c.accent : c.text)),
      );

  Widget _gameMenu(GameFiles game) => SizedBox(
        width: 44,
        height: 44,
        child: PopupMenuButton<String>(
          tooltip: 'More',
          icon: Icon(Icons.more_vert, color: context.c.secondary),
          onSelected: (v) {
            switch (v) {
              case 'resume':
                _resume(game);
              case 'start':
                _start(game);
              case 'together':
                _playTogetherSameGame(game);
              case 'link':
                _linkTwoGames(first: game);
              case 'rename':
                _renameGame(game);
              case 'export':
                _exportSave(game);
              case 'import':
                _importSave(game);
              case 'restore':
                _restoreBackup(game);
              case 'patch':
                _applyPatch(game);
              case 'delete':
                _deleteGame(game);
            }
          },
          itemBuilder: (_) => [
            if (game.states.hasAutoSave())
              const PopupMenuItem(
                  value: 'resume', child: _MenuRow(Icons.play_arrow_rounded, 'Resume')),
            const PopupMenuItem(
                value: 'start', child: _MenuRow(Icons.flag_outlined, 'Start from title screen')),
            const PopupMenuItem(
                value: 'together',
                child: _MenuRow(Icons.group_outlined, 'Play with a friend…')),
            if (_games.any((g) => g.id != game.id))
              const PopupMenuItem(
                  value: 'link', child: _MenuRow(Icons.cable, 'Link with another game…')),
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'rename', child: _MenuRow(Icons.drive_file_rename_outline, 'Rename')),
            const PopupMenuItem(value: 'export', child: _MenuRow(Icons.upload_file_outlined, 'Export save')),
            const PopupMenuItem(value: 'import', child: _MenuRow(Icons.download_outlined, 'Import save')),
            const PopupMenuItem(value: 'restore', child: _MenuRow(Icons.restore_outlined, 'Restore save backup…')),
            const PopupMenuItem(value: 'patch', child: _MenuRow(Icons.auto_fix_high_outlined, 'Apply patch (IPS/UPS/BPS)…')),
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'delete', child: _MenuRow(Icons.delete_outline, 'Delete')),
          ],
        ),
      );

  // Sized to its content (icon + label + padding); the Scaffold anchors it
  // bottom-right above the system navigation bar. (An `alignment` here would
  // make it expand to the Scaffold's loose constraints and run off-screen.)
  Widget _addGameFab(AppColors c) => Material(
        key: const Key('addGameFab'),
        color: c.accent,
        borderRadius: BorderRadius.circular(30),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _library == null ? null : _import,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 22),
            child: SizedBox(
              height: 60,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.add, color: Colors.black, size: 24),
                  const SizedBox(width: 8),
                  Text('Add a game', style: fredoka(18, FontWeight.w600, Colors.black)),
                ],
              ),
            ),
          ),
        ),
      );

  Widget _emptyLibrary(AppColors c) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 48),
        child: Column(
          children: [
            Icon(Icons.videogame_asset_outlined, size: 56, color: c.secondary),
            const SizedBox(height: 16),
            Text('No games yet', style: fredoka(20, FontWeight.w600, c.text)),
            const SizedBox(height: 8),
            Text('Tap “Add a game” to import a .gba file you own.',
                textAlign: TextAlign.center,
                style: nunito(14, FontWeight.w700, c.secondary)),
          ],
        ),
      );

  Widget _noResults(AppColors c) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 32),
        child: Column(
          children: [
            Text('No games match “$_query”',
                textAlign: TextAlign.center,
                style: fredoka(17, FontWeight.w600, c.text)),
            const SizedBox(height: 12),
            TextButton(
              onPressed: _search.clear,
              child: Text('Clear search',
                  style: fredoka(15, FontWeight.w600, c.accentText)),
            ),
          ],
        ),
      );
}

class _MenuRow extends StatelessWidget {
  const _MenuRow(this.icon, this.label);
  final IconData icon;
  final String label;
  @override
  Widget build(BuildContext context) => Row(
        children: [
          Icon(icon, size: 20, color: context.c.text),
          const SizedBox(width: 12),
          Flexible(child: Text(label, overflow: TextOverflow.ellipsis)),
        ],
      );
}
