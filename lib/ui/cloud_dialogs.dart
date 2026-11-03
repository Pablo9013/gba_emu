// The "changed in two places" conflict dialog (M5): keep this device or the
// cloud, showing both dates + device names. The losing side is backed up
// locally by the sync engine.

import 'package:flutter/material.dart';

import '../cloud/cloud_sync.dart';

Future<ConflictChoice> showCloudConflict(BuildContext context, CloudConflict c) async {
  final choice = await showDialog<ConflictChoice>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: Text('“${c.name}” changed in two places'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('This game changed on this device and in the cloud. '
              'Keep which one? The other is backed up on this device.'),
          const SizedBox(height: 14),
          _side('This device', c.local.deviceName, c.local.updatedTime),
          const SizedBox(height: 10),
          _side('Cloud', c.cloud.deviceName, c.cloud.updatedTime),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, ConflictChoice.keepCloud),
          child: const Text('Keep cloud'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, ConflictChoice.keepDevice),
          child: const Text('Keep this device'),
        ),
      ],
    ),
  );
  // No choice (shouldn't happen — barrier is non-dismissible) keeps local.
  return choice ?? ConflictChoice.keepDevice;
}

Widget _side(String label, String device, DateTime when) {
  final t = when.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final stamp = '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SizedBox(width: 92, child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700))),
      Expanded(child: Text('${device.isEmpty ? 'Unknown device' : device}\n$stamp')),
    ],
  );
}
