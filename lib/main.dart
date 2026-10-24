import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import 'emulator/game_library.dart';
import 'emulator/gba_core.dart';
import 'input/controller_mappings.dart';
import 'ui/controller_mapping_screen.dart';
import 'ui/emulator_screen.dart';
import 'ui/settings_screen.dart';

/// Shown on the About / licenses page. Keep in sync with pubspec `version`.
const String appVersion = 'v0.5.0';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // mGBA is MPL-2.0: surface its full licence text on the About page.
  LicenseRegistry.addLicense(() async* {
    final text = await rootBundle.loadString('native/third_party/mgba/LICENSE');
    yield LicenseEntryWithLineBreaks(const ['mGBA'], text);
  });
  runApp(const GbaApp());
}

class GbaApp extends StatelessWidget {
  const GbaApp({super.key});

  /// Brand palette: orange on black.
  static const _orange = Color(0xFFFF991C);

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: _orange,
      brightness: Brightness.dark,
      primary: _orange,
      onPrimary: Colors.black,
      secondary: _orange,
      onSecondary: Colors.black,
      surface: Colors.black,
      onSurface: Colors.white,
    );
    final theme = ThemeData(
      colorScheme: scheme,
      scaffoldBackgroundColor: Colors.black,
      useMaterial3: true,
      // M3 defaults the FAB to primaryContainer (a softer orange); force the
      // exact brand orange with black text/icon.
      floatingActionButtonTheme: const FloatingActionButtonThemeData(
        backgroundColor: _orange,
        foregroundColor: Colors.black,
      ),
    );
    return MaterialApp(
      title: 'GBA Emu', // working title — pick your own brand before release
      theme: theme,
      darkTheme: theme,
      themeMode: ThemeMode.dark, // always the orange-on-black brand look
      home: const LibraryScreen(),
    );
  }
}

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  GameLibrary? _library;
  List<GameFiles> _games = const [];

  @override
  void initState() {
    super.initState();
    _refresh();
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
    final game = await _library!.import(path);
    await _refresh();
    if (mounted) _play(game);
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
      PatchResult.ok => 'Created “${patched.game!.name}” — tap it to play',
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
      if (mounted) _snack('Save imported for “${game.name}”');
    } catch (_) {
      if (mounted) _snack('Could not import that save file');
    }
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
      builder: (_) => SettingsScreen(library: _library!),
    ));
    await _refresh();
  }

  void _showAbout() {
    showLicensePage(
      context: context,
      applicationName: 'GBA Emu',
      applicationVersion: appVersion,
      applicationLegalese: 'Built on the mGBA emulator core, used under the '
          'Mozilla Public License 2.0.\n'
          'mGBA source: https://github.com/mgba-emu/mgba\n\n'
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
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => EmulatorScreen(game: game, resume: resume),
      ),
    );
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Games'), actions: [
        IconButton(
          tooltip: 'Controls',
          icon: const Icon(Icons.sports_esports_outlined),
          onPressed: _openControls,
        ),
        PopupMenuButton<String>(
          tooltip: 'More',
          onSelected: (v) {
            switch (v) {
              case 'settings':
                _openSettings();
              case 'about':
                _showAbout();
            }
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'settings', child: Text('Settings')),
            PopupMenuItem(value: 'about', child: Text('About')),
          ],
        ),
      ]),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _library == null ? null : _import,
        icon: const Icon(Icons.add),
        label: const Text('Import ROM'),
      ),
      body: _games.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  'Import a .gba file you own to start playing.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ListView.builder(
              itemCount: _games.length,
              itemBuilder: (context, i) {
                final game = _games[i];
                final canResume = game.states.hasAutoSave();
                return ListTile(
                  leading: const Icon(Icons.videogame_asset_outlined),
                  title: Text(game.name),
                  subtitle: canResume ? const Text('Has a resume point') : null,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (canResume)
                        TextButton(
                          onPressed: () => _play(game, resume: true),
                          child: const Text('Resume'),
                        ),
                      PopupMenuButton<String>(
                        tooltip: 'More',
                        onSelected: (v) {
                          switch (v) {
                            case 'rename':
                              _renameGame(game);
                            case 'export':
                              _exportSave(game);
                            case 'import':
                              _importSave(game);
                            case 'patch':
                              _applyPatch(game);
                            case 'delete':
                              _deleteGame(game);
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(
                            value: 'rename',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.drive_file_rename_outline),
                              title: Text('Rename'),
                            ),
                          ),
                          PopupMenuItem(
                            value: 'export',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.upload_file_outlined),
                              title: Text('Export save'),
                            ),
                          ),
                          PopupMenuItem(
                            value: 'import',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.download_outlined),
                              title: Text('Import save'),
                            ),
                          ),
                          PopupMenuItem(
                            value: 'patch',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.auto_fix_high_outlined),
                              title: Text('Apply patch (IPS/UPS/BPS)…'),
                            ),
                          ),
                          PopupMenuDivider(),
                          PopupMenuItem(
                            value: 'delete',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.delete_outline),
                              title: Text('Delete'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  onTap: () => _play(game),
                );
              },
            ),
    );
  }
}
