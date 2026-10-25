import 'dart:io';

import 'package:flutter/services.dart';

/// Loads the bundled Fredoka + Nunito fonts so golden/preview renders use the
/// real typefaces instead of the test placeholder font.
Future<void> loadTestFonts() async {
  const families = {
    'Fredoka': 'assets/fonts/Fredoka.ttf',
    'Nunito': 'assets/fonts/Nunito.ttf',
  };
  for (final e in families.entries) {
    final bytes = File(e.value).readAsBytesSync();
    await (FontLoader(e.key)..addFont(Future.value(ByteData.view(bytes.buffer))))
        .load();
  }
}
