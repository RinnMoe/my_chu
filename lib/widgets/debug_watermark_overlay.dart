import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/build_info.dart';
import '../services/debug_watermark_controller.dart';

/// Draws a non-interactive, full-screen diagonal watermark over non-release builds.
///
/// In release builds this widget compiles down to returning [child] directly
/// unless [enabledOverride] is explicitly provided (for testing).
class DebugWatermarkOverlay extends StatelessWidget {
  const DebugWatermarkOverlay({
    super.key,
    required this.child,
    this.controller,
    this.buildInfo,
    this.enabledOverride,
  });

  static const String watermarkLabel = 'MyCHU Debug';

  final Widget child;
  final DebugWatermarkController? controller;
  final BuildInfo? buildInfo;

  /// Test-only override for the compile-time `!kReleaseMode` gate.
  final bool? enabledOverride;

  @override
  Widget build(BuildContext context) {
    final supported = enabledOverride ?? !kReleaseMode;
    if (!supported) return child;

    final effectiveController = controller ?? DebugWatermarkController.instance;
    final subtitle = debugWatermarkSubtitleForBuildInfo(
      buildInfo ?? BuildInfo.current,
    );

    return ValueListenableBuilder<bool>(
      valueListenable: effectiveController.enabled,
      builder: (context, isEnabled, content) {
        if (!isEnabled) return content ?? const SizedBox.shrink();

        final theme = Theme.of(context);
        final alpha = theme.brightness == Brightness.dark ? 0.08 : 0.07;
        final color = theme.colorScheme.onSurface.withValues(alpha: alpha);

        return Stack(
          fit: StackFit.passthrough,
          children: [
            if (content != null) content,
            Positioned.fill(
              child: IgnorePointer(
                child: ExcludeSemantics(
                  child: RepaintBoundary(
                    child: CustomPaint(
                      key: const ValueKey('debug-watermark-paint'),
                      painter: _DebugWatermarkPainter(
                        label: watermarkLabel,
                        subtitle: subtitle,
                        color: color,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
      child: child,
    );
  }
}

class _DebugWatermarkPainter extends CustomPainter {
  const _DebugWatermarkPainter({
    required this.label,
    required this.subtitle,
    required this.color,
  });

  final String label;
  final String subtitle;
  final Color color;

  static const double _angle = -math.pi / 6; // -30°

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final labelPainter = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          color: color,
          fontSize: 15,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.8,
          height: 1.15,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

    final subtitlePainter = TextPainter(
      text: TextSpan(
        text: subtitle,
        style: TextStyle(
          color: color,
          fontSize: 10.5,
          fontWeight: FontWeight.w400,
          letterSpacing: 0.3,
          height: 1.2,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

    final stampWidth = math.max(labelPainter.width, subtitlePainter.width);
    final horizontalStep = math.max(stampWidth + 64.0, 210.0);
    const verticalStep = 128.0;

    final diagonal = math.sqrt(
      size.width * size.width + size.height * size.height,
    );

    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(size.width / 2, size.height / 2);
    canvas.rotate(_angle);

    final startX = -diagonal;
    final endX = diagonal;
    final startY = -diagonal;
    final endY = diagonal;

    var rowIndex = 0;
    for (var y = startY; y <= endY; y += verticalStep) {
      final rowOffset = rowIndex.isOdd ? horizontalStep / 2 : 0.0;
      for (var x = startX + rowOffset; x <= endX; x += horizontalStep) {
        labelPainter.paint(
          canvas,
          Offset(x - labelPainter.width / 2, y - labelPainter.height),
        );
        subtitlePainter.paint(
          canvas,
          Offset(x - subtitlePainter.width / 2, y + 2),
        );
      }
      rowIndex++;
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _DebugWatermarkPainter oldDelegate) {
    return oldDelegate.label != label ||
        oldDelegate.subtitle != subtitle ||
        oldDelegate.color != color;
  }
}
