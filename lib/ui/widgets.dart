// Small shared building blocks for the Playful UI.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// Status-bar icon colours for the current theme. (On Android 15+/edge-to-edge
/// the bar colour itself is forced transparent, so we draw our own scrim — see
/// [ScrimmedScaffold] — and only use this for icon brightness.)
SystemUiOverlayStyle statusBarStyle(AppColors c) => SystemUiOverlayStyle(
      statusBarColor: c.background, // honoured pre-Android-15; ignored after
      systemNavigationBarColor: c.background,
      statusBarIconBrightness: c.dark ? Brightness.light : Brightness.dark,
      systemNavigationBarIconBrightness: c.dark ? Brightness.light : Brightness.dark,
      statusBarBrightness: c.dark ? Brightness.dark : Brightness.light, // iOS
    );

/// A [Scaffold] that draws its own solid status-bar scrim in the theme
/// background colour, so scrolling content never shows through the status bar —
/// works even on Android 15+ where `statusBarColor` is ignored. The scrim is a
/// non-scrolling band of height `MediaQuery.viewPadding.top`; the body is inset
/// for the remaining (bottom / side) system areas via SafeArea.
class ScrimmedScaffold extends StatelessWidget {
  const ScrimmedScaffold({super.key, required this.child, this.floatingActionButton});

  final Widget child; // the scrollable body
  final Widget? floatingActionButton;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: statusBarStyle(c),
      child: Scaffold(
        floatingActionButton: floatingActionButton,
        body: Column(
          children: [
            Container(height: MediaQuery.viewPaddingOf(context).top, color: c.background),
            Expanded(child: SafeArea(top: false, child: child)),
          ],
        ),
      ),
    );
  }
}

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
