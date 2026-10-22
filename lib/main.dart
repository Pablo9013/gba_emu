import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'emulator/game_library.dart';
import 'input/controller_mappings.dart';
import 'ui/controller_mapping_screen.dart';
import 'ui/emulator_screen.dart';

void main() {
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
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Pick a .gba file')));
      }
      return;
    }
    final game = await _library!.import(path);
    await _refresh();
    if (mounted) _play(game);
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
                  trailing: canResume
                      ? TextButton(
                          onPressed: () => _play(game, resume: true),
                          child: const Text('Resume'),
                        )
                      : null,
                  onTap: () => _play(game),
                );
              },
            ),
    );
  }
}
