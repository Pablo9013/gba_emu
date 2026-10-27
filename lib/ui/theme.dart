// The v0.6 "Playful" theme: dark/light modes crossed with four accent colours.
//
// Everything visual flows from two settings — [AppThemeMode] and [Accent] —
// through [buildTheme]. Colours that Material's [ColorScheme] doesn't model
// cleanly (the accent's soft "tint", its dark "deep" text shade for light
// backgrounds, a second surface, borders and secondary text) live on the
// [AppColors] theme extension, so widgets read them via `context.c` instead of
// hard-coding hex. Fonts: Fredoka for headings/buttons/labels, Nunito for body.

import 'package:flutter/material.dart';

/// The four brand accents. [main] is the fill (black always reads on it);
/// [tint] is a soft wash (B button, chips); [deep] is the accent as *text* on a
/// light background (never use [main] as text on light).
enum Accent {
  orange(Color(0xFFFF991C), Color(0xFFFFD9A8), Color(0xFFA85A00)),
  green(Color(0xFF3DDC84), Color(0xFFBDF3D3), Color(0xFF1B7F45)),
  red(Color(0xFFFF5A5F), Color(0xFFFFC9CB), Color(0xFFC0262C)),
  purple(Color(0xFFB98CFF), Color(0xFFE3D3FF), Color(0xFF6B3FC4)),
  pink(Color(0xFFFF5CA8), Color(0xFFFFD1E6), Color(0xFFB02566));

  const Accent(this.main, this.tint, this.deep);
  final Color main;
  final Color tint;
  final Color deep;

  String get label => switch (this) {
        Accent.orange => 'Orange',
        Accent.green => 'Green',
        Accent.red => 'Red',
        Accent.purple => 'Purple',
        Accent.pink => 'Pink',
      };

  static Accent byName(String? name) =>
      values.firstWhere((a) => a.name == name, orElse: () => Accent.orange);
}

enum AppThemeMode {
  dark,
  light;

  bool get isDark => this == AppThemeMode.dark;

  static AppThemeMode byName(String? name) =>
      values.firstWhere((m) => m.name == name, orElse: () => AppThemeMode.dark);
}

/// Font families (bundled; see pubspec).
const String headingFont = 'Fredoka';
const String bodyFont = 'Nunito';

/// Colours not covered by [ColorScheme]. Read via `context.c`.
@immutable
class AppColors extends ThemeExtension<AppColors> {
  const AppColors({
    required this.accent,
    required this.onAccent,
    required this.tint,
    required this.deep,
    required this.background,
    required this.surface,
    required this.surface2,
    required this.text,
    required this.secondary,
    required this.border,
    required this.dark,
  });

  final Color accent; // == colorScheme.primary; kept for convenience
  final Color onAccent; // black, on any accent fill
  final Color tint; // soft accent wash
  final Color deep; // accent as text on a light background
  final Color background;
  final Color surface; // cards
  final Color surface2; // inputs, segmented backgrounds
  final Color text;
  final Color secondary; // secondary text
  final Color border; // dividers / card borders (light theme)
  final bool dark;

  /// Accent text safe on the current background: [accent] on dark, [deep] on
  /// light. Use this instead of choosing a shade by hand.
  Color get accentText => dark ? accent : deep;

  @override
  AppColors copyWith({
    Color? accent,
    Color? onAccent,
    Color? tint,
    Color? deep,
    Color? background,
    Color? surface,
    Color? surface2,
    Color? text,
    Color? secondary,
    Color? border,
    bool? dark,
  }) =>
      AppColors(
        accent: accent ?? this.accent,
        onAccent: onAccent ?? this.onAccent,
        tint: tint ?? this.tint,
        deep: deep ?? this.deep,
        background: background ?? this.background,
        surface: surface ?? this.surface,
        surface2: surface2 ?? this.surface2,
        text: text ?? this.text,
        secondary: secondary ?? this.secondary,
        border: border ?? this.border,
        dark: dark ?? this.dark,
      );

  @override
  AppColors lerp(ThemeExtension<AppColors>? other, double t) {
    if (other is! AppColors) return this;
    return AppColors(
      accent: Color.lerp(accent, other.accent, t)!,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      tint: Color.lerp(tint, other.tint, t)!,
      deep: Color.lerp(deep, other.deep, t)!,
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surface2: Color.lerp(surface2, other.surface2, t)!,
      text: Color.lerp(text, other.text, t)!,
      secondary: Color.lerp(secondary, other.secondary, t)!,
      border: Color.lerp(border, other.border, t)!,
      dark: t < 0.5 ? dark : other.dark,
    );
  }
}

/// Builds the full [ThemeData] for a [mode] + [accent] combination.
ThemeData buildTheme(AppThemeMode mode, Accent accent) {
  final dark = mode.isDark;
  final background = dark ? const Color(0xFF000000) : const Color(0xFFFFF7EE);
  final surface = dark ? const Color(0xFF161616) : const Color(0xFFFFFFFF);
  final surface2 = dark ? const Color(0xFF262626) : const Color(0xFFF3E6D6);
  final text = dark ? const Color(0xFFFFFFFF) : const Color(0xFF141414);
  final secondary = dark ? const Color(0xFFA3A3A3) : const Color(0xFF5C5C5C);
  final border = dark ? const Color(0xFF2A2A2A) : const Color(0xFFEBDCC9);

  final colors = AppColors(
    accent: accent.main,
    onAccent: Colors.black,
    tint: accent.tint,
    deep: accent.deep,
    background: background,
    surface: surface,
    surface2: surface2,
    text: text,
    secondary: secondary,
    border: border,
    dark: dark,
  );

  final scheme = ColorScheme(
    brightness: dark ? Brightness.dark : Brightness.light,
    primary: accent.main,
    onPrimary: Colors.black,
    secondary: accent.main,
    onSecondary: Colors.black,
    surface: surface,
    onSurface: text,
    error: const Color(0xFFC0262C),
    onError: Colors.white,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: scheme.brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: background,
    fontFamily: bodyFont,
    extensions: [colors],
    floatingActionButtonTheme: const FloatingActionButtonThemeData(
      backgroundColor: null, // set per-FAB (always accent + black content)
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: surface2,
      contentTextStyle: TextStyle(color: text, fontFamily: bodyFont),
      behavior: SnackBarBehavior.floating,
    ),
    dialogTheme: DialogThemeData(backgroundColor: surface),
  );
}

/// Convenient access to the accent/base palette: `context.c.accent`, etc.
extension AppColorsContext on BuildContext {
  AppColors get c => Theme.of(this).extension<AppColors>()!;
}
