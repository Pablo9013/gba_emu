import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/ui/gamepad_layout.dart';
import 'package:gba_emu/ui/theme.dart';

// --- WCAG relative luminance + contrast ------------------------------------

double _lin(double c) =>
    c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color c) =>
    0.2126 * _lin(c.r) + 0.7152 * _lin(c.g) + 0.0722 * _lin(c.b);

double contrast(Color a, Color b) {
  final la = _luminance(a), lb = _luminance(b);
  final hi = math.max(la, lb), lo = math.min(la, lb);
  return (hi + 0.05) / (lo + 0.05);
}

class _MemStore implements LayoutStore {
  String? data;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> write(String d) async => data = d;
}

void main() {
  test('contrast() matches a known WCAG value (black on white = 21:1)', () {
    expect(contrast(Colors.black, Colors.white), closeTo(21, 0.1));
  });

  group('persistence', () {
    test('defaults are dark + orange and round-trip through JSON', () async {
      final s = LayoutSettings.defaults();
      expect(s.themeMode, AppThemeMode.dark);
      expect(s.accent, Accent.orange);

      final store = _MemStore();
      s
        ..themeMode = AppThemeMode.light
        ..accent = Accent.purple;
      await LayoutRepository(store).save(s);
      final loaded = await LayoutRepository(store).load();
      expect(loaded.themeMode, AppThemeMode.light);
      expect(loaded.accent, Accent.purple);
    });

    test('a v2 settings file (no theme) migrates to dark + orange', () async {
      final store = _MemStore()
        ..data = jsonEncode({
          'version': 2,
          'opacity': 0.5,
          'haptics': true,
          'hideSystemBars': true,
        });
      final loaded = await LayoutRepository(store).load();
      expect(loaded.themeMode, AppThemeMode.dark);
      expect(loaded.accent, Accent.orange);
      expect(loaded.hideSystemBars, isTrue); // existing fields preserved
    });

    test('unknown enum names fall back to the defaults', () {
      expect(Accent.byName('chartreuse'), Accent.orange);
      expect(AppThemeMode.byName(null), AppThemeMode.dark);
    });
  });

  group('ColorScheme + extension mapping (all 8 combinations)', () {
    for (final mode in AppThemeMode.values) {
      for (final accent in Accent.values) {
        test('$mode / $accent', () {
          final theme = buildTheme(mode, accent);
          final cs = theme.colorScheme;
          final c = theme.extension<AppColors>()!;

          // Accent is the primary; black is always the on-accent colour.
          expect(cs.primary, accent.main);
          expect(cs.onPrimary, Colors.black);
          expect(c.accent, accent.main);
          expect(c.onAccent, Colors.black);
          expect(c.tint, accent.tint);
          expect(c.deep, accent.deep);

          // Base palette matches the mode.
          final dark = mode.isDark;
          expect(cs.brightness, dark ? Brightness.dark : Brightness.light);
          expect(theme.scaffoldBackgroundColor,
              dark ? const Color(0xFF000000) : const Color(0xFFFFF7EE));
          expect(cs.surface, dark ? const Color(0xFF161616) : const Color(0xFFFFFFFF));
          expect(c.surface2, dark ? const Color(0xFF262626) : const Color(0xFFF3E6D6));
          expect(c.text, dark ? const Color(0xFFFFFFFF) : const Color(0xFF141414));
          expect(c.secondary, dark ? const Color(0xFFA3A3A3) : const Color(0xFF5C5C5C));
          expect(c.border, dark ? const Color(0xFF2A2A2A) : const Color(0xFFEBDCC9));

          // accentText follows the background: main on dark, deep on light.
          expect(c.accentText, dark ? accent.main : accent.deep);
          expect(theme.textTheme.bodyMedium?.fontFamily ?? bodyFont, bodyFont);
        });
      }
    }
  });

  group('contrast: every rendered text/background pair passes AA', () {
    // 4.5:1 for normal text, 3:1 for large (>=24px) text.
    const normal = 4.5, large = 3.0;

    for (final mode in AppThemeMode.values) {
      for (final accent in Accent.values) {
        test('$mode / $accent', () {
          final c = buildTheme(mode, accent).extension<AppColors>()!;

          void ok(Color fg, Color bg, double min, String what) {
            final r = contrast(fg, bg);
            expect(r, greaterThanOrEqualTo(min),
                reason: '$mode/$accent $what = ${r.toStringAsFixed(2)}:1');
          }

          // Body / heading text on every surface it sits on.
          for (final bg in [c.background, c.surface, c.surface2]) {
            ok(c.text, bg, normal, 'text');
            ok(c.secondary, bg, normal, 'secondary');
          }
          // Black content on an accent fill (FAB, A button, Play, segmented,
          // Jump-back-in card) and on the tint fill (B button, soft chip).
          ok(c.onAccent, c.accent, normal, 'onAccent/accent');
          ok(c.onAccent, c.tint, normal, 'onAccent/tint');
          // The relative-time pill: accent text on a black pill, both themes.
          ok(c.accent, Colors.black, normal, 'accent/black-pill');
          // Accent-coloured text on the themed background/surface (headings,
          // links). Uses main on dark, deep on light — never on tint/surface2.
          ok(c.accentText, c.background, normal, 'accentText/background');
          ok(c.accentText, c.surface, normal, 'accentText/surface');
          // The accent border around the game image is large/decorative (3:1).
          ok(c.accent, Colors.black, large, 'accent/game-border');
        });
      }
    }
  });
}
