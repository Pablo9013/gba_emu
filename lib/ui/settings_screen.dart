// App settings. Currently: the optional official GBA BIOS. Without one, the
// emulator uses mGBA's built-in high-level BIOS, which runs the vast majority
// of games; a real BIOS improves accuracy for the few that need it. We never
// bundle a BIOS — the user supplies their own dump.

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../emulator/game_library.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.library});

  final GameLibrary library;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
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
      BiosResult.wrongChecksum =>
        'That file doesn’t match the official GBA BIOS',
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
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
            child: Text('BIOS', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
          ListTile(
            leading: Icon(_hasBios ? Icons.verified_outlined : Icons.memory),
            title: Text(_hasBios
                ? 'Official BIOS installed'
                : 'Using built-in HLE BIOS'),
            subtitle: Text(_hasBios
                ? 'Games run with the real GBA BIOS.'
                : 'Works for almost every game. Import a real gba_bios.bin for '
                    'maximum accuracy.'),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                FilledButton.icon(
                  onPressed: _importBios,
                  icon: const Icon(Icons.file_open_outlined),
                  label: Text(_hasBios ? 'Replace BIOS' : 'Import BIOS'),
                ),
                const SizedBox(width: 12),
                if (_hasBios)
                  TextButton(
                      onPressed: _removeBios, child: const Text('Remove')),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(
              'The BIOS must be a 16 KB dump of the official GBA BIOS. '
              'This app never includes one — dump it from your own device.',
              style: TextStyle(
                  color: colors.onSurface.withValues(alpha: 0.6), fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}
