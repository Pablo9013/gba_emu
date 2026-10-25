// Small shared building blocks for the Playful UI.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// A solid status bar in the theme background colour, with icons that contrast
/// it. Wrap a screen in `AnnotatedRegion(value: statusBarStyle(context.c), …)`
/// so scrolling content never shows through the (otherwise transparent) bar.
SystemUiOverlayStyle statusBarStyle(AppColors c) => SystemUiOverlayStyle(
      statusBarColor: c.background,
      systemNavigationBarColor: c.background,
      // Android icon colour.
      statusBarIconBrightness: c.dark ? Brightness.light : Brightness.dark,
      systemNavigationBarIconBrightness: c.dark ? Brightness.light : Brightness.dark,
      // iOS: brightness of the content *behind* the bar.
      statusBarBrightness: c.dark ? Brightness.dark : Brightness.light,
    );

/// Fredoka (headings / buttons / labels).
TextStyle fredoka(double size, FontWeight weight, Color color) => TextStyle(
    fontFamily: headingFont,
    fontSize: size,
    fontWeight: weight,
    color: color,
    height: 1.1);

/// Nunito (body).
TextStyle nunito(double size, FontWeight weight, Color color) => TextStyle(
    fontFamily: bodyFont, fontSize: size, fontWeight: weight, color: color);

/// A circular icon button on the surface colour (headers, back buttons). In the
/// light theme it gets a 1 px border; in the dark theme none.
class CircleButton extends StatelessWidget {
  const CircleButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.size = 48,
    this.tooltip,
  });

  final IconData icon;
  final VoidCallback onPressed;
  final double size;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final button = Material(
      color: c.surface,
      shape: CircleBorder(
          side: c.dark ? BorderSide.none : BorderSide(color: c.border)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onPressed,
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(icon, color: c.text, size: size * 0.46),
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

/// A rounded surface "card": white with a 1 px border in the light theme,
/// borderless in the dark theme.
class SurfaceCard extends StatelessWidget {
  const SurfaceCard({
    super.key,
    required this.child,
    this.radius = 22,
    this.padding,
    this.onTap,
  });

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final decoration = BoxDecoration(
      color: c.surface,
      borderRadius: BorderRadius.circular(radius),
      border: c.dark ? null : Border.all(color: c.border),
    );
    final content = Padding(
      padding: padding ?? EdgeInsets.zero,
      child: child,
    );
    if (onTap == null) {
      return DecoratedBox(decoration: decoration, child: content);
    }
    return Material(
      color: c.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: c.dark ? BorderSide.none : BorderSide(color: c.border),
      ),
      child: InkWell(onTap: onTap, child: content),
    );
  }
}
