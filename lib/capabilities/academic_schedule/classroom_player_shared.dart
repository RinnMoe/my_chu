import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../services/logging/logger.dart';
import '../../theme/app_palette.dart';

/// Screen wakelock abstraction shared by classroom live and replay engines.
abstract class ClassroomWakelock {
  Future<void> enable();
  Future<void> disable();
}

class WakelockPlusClassroomWakelock implements ClassroomWakelock {
  const WakelockPlusClassroomWakelock();

  @override
  Future<void> enable() async {
    try {
      await WakelockPlus.enable();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '设置课堂播放常亮失败');
    }
  }

  @override
  Future<void> disable() async {
    try {
      await WakelockPlus.disable();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '恢复课堂播放常亮失败');
    }
  }
}

enum ClassroomDualLayout { inset, split }

/// Selects view 1 first, then any teacher view, then the first available item.
T pickDefaultClassroomSource<T>(
  List<T> sources, {
  required int Function(T) viewNumber,
  required bool Function(T) isTeacher,
}) {
  for (final source in sources) {
    if (viewNumber(source) == 1) return source;
  }
  for (final source in sources) {
    if (isTeacher(source)) return source;
  }
  return sources.first;
}

/// Dark Material 3 theme derived from the active color scheme's primary seed.
ThemeData buildClassroomFullscreenTheme(BuildContext context) {
  final base = Theme.of(context);
  final colors = resolveAppColorScheme(
    Brightness.dark,
    seedColor: base.colorScheme.primary,
  );
  return ThemeData.from(colorScheme: colors, useMaterial3: true).copyWith(
    extensions: const [AppSemanticColors.dark],
    iconTheme: base.iconTheme.copyWith(color: colors.onSurface),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(foregroundColor: colors.onSurface),
    ),
  );
}

/// Pushes a landscape immersive fullscreen route and restores portrait-up +
/// landscape orientations on exit.
Future<void> pushClassroomFullscreenPage(
  BuildContext context, {
  required WidgetBuilder builder,
  required Future<void> Function() onExit,
}) async {
  try {
    unawaited(
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]),
    );
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: builder));
  } finally {
    unawaited(onExit());
    unawaited(
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]),
    );
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  }
}

/// Shared 20%-80% draggable split divider between dual fullscreen pictures.
class ClassroomSplitDivider extends StatelessWidget {
  const ClassroomSplitDivider({
    super.key,
    required this.fraction,
    required this.totalWidth,
    required this.onChanged,
    required this.onInteractionStart,
    required this.onInteractionEnd,
  });

  final double fraction;
  final double totalWidth;
  final ValueChanged<double> onChanged;
  final VoidCallback onInteractionStart;
  final VoidCallback onInteractionEnd;

  @override
  Widget build(BuildContext context) {
    final availableWidth = totalWidth - 32;
    return Semantics(
      label: '调整左右画面大小',
      value: '${(fraction * 100).round()}%',
      increasedValue: '${((fraction + .05).clamp(.2, .8) * 100).round()}%',
      decreasedValue: '${((fraction - .05).clamp(.2, .8) * 100).round()}%',
      onIncrease: () => onChanged((fraction + .05).clamp(.2, .8)),
      onDecrease: () => onChanged((fraction - .05).clamp(.2, .8)),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => onInteractionStart(),
        onHorizontalDragUpdate: (details) {
          if (availableWidth <= 0) return;
          onChanged((fraction + details.delta.dx / availableWidth).clamp(.2, .8));
        },
        onHorizontalDragEnd: (_) => onInteractionEnd(),
        onHorizontalDragCancel: onInteractionEnd,
        child: SizedBox(
          width: 32,
          height: 96,
          child: Center(
            child: Container(
              width: 4,
              height: 48,
              decoration: BoxDecoration(
                color: Colors.white54,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Reserves a consistent 16:9 stage and toolbar row across idle/loading/error.
class ClassroomPlayerPlaceholder extends StatelessWidget {
  const ClassroomPlayerPlaceholder({
    super.key,
    required this.child,
    required this.toolbar,
  });

  final Widget child;
  final Widget toolbar;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: ColoredBox(
            color: Colors.black,
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: child,
              ),
            ),
          ),
        ),
      ),
      toolbar,
    ],
  );
}

/// Shared inline and fullscreen failure view showing the actual failure reason
/// with retry and school web fallback actions.
class ClassroomPlayerFailureView extends StatelessWidget {
  const ClassroomPlayerFailureView({
    super.key,
    required this.message,
    required this.onRetry,
    required this.onOpenSchoolPage,
  });

  final String message;
  final VoidCallback onRetry;
  final VoidCallback onOpenSchoolPage;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        message,
        textAlign: TextAlign.center,
        style: const TextStyle(color: Colors.white70),
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 12,
        runSpacing: 8,
        alignment: WrapAlignment.center,
        children: [
          FilledButton.tonal(onPressed: onRetry, child: const Text('重试')),
          TextButton(
            onPressed: onOpenSchoolPage,
            child: const Text('打开网页版', style: TextStyle(color: Colors.white70)),
          ),
        ],
      ),
    ],
  );
}
