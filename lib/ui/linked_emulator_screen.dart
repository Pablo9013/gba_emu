// Runs two games linked over the (in-process) link cable. Built from two
// GameSessions plus the shared painter and gamepad widgets.
//
// NOTE: this is a placeholder wired up in M1 step 3 (library entry points +
// picker). The real two-session implementation — dual-screen layout, active
// outline, Switch, input/audio following the active game, perf overlay, and the
// save backups — lands in step 4.

import 'package:flutter/material.dart';

import '../emulator/game_library.dart';

class LinkedEmulatorScreen extends StatelessWidget {
  const LinkedEmulatorScreen({super.key, required this.gameA, required this.gameB});

  /// The two different games being linked (gameA drives as player 0).
  final GameFiles gameA;
  final GameFiles gameB;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Link play')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '${gameA.name}  ⇄  ${gameB.name}\n\nLinked play arrives in step 4.',
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );
  }
}
