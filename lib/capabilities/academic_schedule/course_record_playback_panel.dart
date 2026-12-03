import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/auth_service.dart';
import '../../services/logging/logger.dart';
import '../../widgets/app_selection.dart';
import 'classroom_playback_engine.dart';
import 'classroom_playback_store.dart';
import 'classroom_player_inset.dart';
import 'classroom_player_shared.dart';
import 'classroom_player_view_settings.dart';
import 'classroom_recording_repository.dart';

/// Native Android replay surface shown above the selected lesson materials.
///
/// The panel never fetches media until the user starts playback. External time
/// actions call [CourseRecordPlaybackPanelState.seekToSeconds], which starts
/// playback at that position when the player is still idle.
class CourseRecordPlaybackPanel extends StatefulWidget {
  const CourseRecordPlaybackPanel({
    super.key,
    required this.lesson,
    required this.repository,
    required this.store,
    required this.onOpenSchoolPage,
    this.coordinator,
    this.onPlayNext,
    this.initialSpeed = 1,
    this.onSpeedChanged,
  });

  final ClassroomLesson lesson;
  final ClassroomRecordingRepository repository;
  final ClassroomPlaybackStore store;
  final VoidCallback onOpenSchoolPage;
  final Future<void> Function(bool fullscreen)? onPlayNext;

  /// Speed carried over from the previous lesson of the same visit.
  final double initialSpeed;

  /// Reports the chosen speed so the next lesson starts where this one left.
  final ValueChanged<double>? onSpeedChanged;

  /// Test seam. Production panels create their own coordinator.
  final ClassroomPlaybackCoordinator? coordinator;

  @override
  State<CourseRecordPlaybackPanel> createState() =>
      CourseRecordPlaybackPanelState();
}

class CourseRecordPlaybackPanelState extends State<CourseRecordPlaybackPanel>
    with WidgetsBindingObserver {
  late final ClassroomPlaybackCoordinator _coordinator;
  Duration? _savedPosition;
  bool _fullscreen = false;
  bool _released = false;
  final _nextCountdown = ValueNotifier<int?>(null);
  Timer? _nextTimer;
  bool _endHandled = false;
  bool _foreground = true;
  Completer<void>? _fullscreenDone;
  ModalRoute<dynamic>? _ownerRoute;

  @override
  void initState() {
    super.initState();
    _coordinator =
        widget.coordinator ??
        ClassroomPlaybackCoordinator(
          lessonId: widget.lesson.id,
          loadSources:
              () => widget.repository.playbackSources(widget.lesson.id),
          store: widget.store,
        );
    AuthService.identityRevisionNotifier.addListener(_onIdentityChanged);
    WidgetsBinding.instance.addObserver(this);
    _coordinator.addListener(_onPlaybackChanged);
    if (widget.initialSpeed != 1) {
      unawaited(_coordinator.setSpeed(widget.initialSpeed));
    }
    unawaited(_loadSavedPosition());
  }

  @override
  void dispose() {
    _nextTimer?.cancel();
    _coordinator.removeListener(_onPlaybackChanged);
    _nextCountdown.dispose();
    AuthService.identityRevisionNotifier.removeListener(_onIdentityChanged);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_coordinator.shutdown());
    super.dispose();
  }

  void _onIdentityChanged() {
    if (_released) return;
    _released = true;
    _cancelNext();
    unawaited(_coordinator.shutdown());
    if (_fullscreen && mounted) {
      final ownerRoute = _ownerRoute;
      if (ownerRoute != null) {
        Navigator.of(context).popUntil((route) => route == ownerRoute);
      } else {
        Navigator.of(context).maybePop();
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _foreground = false;
      _cancelNext();
      unawaited(_coordinator.handleAppBackground());
    } else if (state == AppLifecycleState.resumed) {
      _foreground = true;
      _coordinator.handleAppForeground();
    }
  }

  void _onPlaybackChanged() {
    final ended =
        _coordinator.status == ClassroomPlaybackStatus.ready &&
        _coordinator.mainSession?.isEnded == true;
    if (!ended) {
      _endHandled = false;
      _cancelNext();
      return;
    }
    if (_endHandled || !_foreground || _released || widget.onPlayNext == null) {
      return;
    }
    _endHandled = true;
    _nextCountdown.value = 10;
    _nextTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_foreground ||
          !mounted ||
          _released ||
          (!_fullscreen && ModalRoute.of(context)?.isCurrent != true)) {
        _cancelNext();
        return;
      }
      final remaining = (_nextCountdown.value ?? 1) - 1;
      if (remaining <= 0) {
        unawaited(_playNext());
      } else {
        _nextCountdown.value = remaining;
      }
    });
  }

  void _cancelNext() {
    _nextTimer?.cancel();
    _nextTimer = null;
    _nextCountdown.value = null;
  }

  Future<void> _playNext() async {
    if (_nextCountdown.value == null) return;
    _cancelNext();
    final wasFullscreen = _fullscreen;
    if (wasFullscreen) {
      Navigator.of(context).pop();
      await _fullscreenDone?.future;
    }
    if (mounted && !_released && _foreground) {
      await widget.onPlayNext?.call(wasFullscreen);
    }
  }

  Future<void> playFromStart({bool fullscreen = false}) async {
    await _coordinator.start(initialPosition: Duration.zero);
    if (mounted && !_released && _foreground && fullscreen) {
      unawaited(_openFullscreen());
    }
  }

  Future<void> _loadSavedPosition() async {
    try {
      final saved = await _coordinator.store.positionFor(widget.lesson.id);
      if (!mounted) return;
      if (saved != null && saved > const Duration(seconds: 3)) {
        setState(() => _savedPosition = saved);
      }
    } catch (error, stackTrace) {
      // A missing local hint never blocks playback.
      AppLogger.error(error, stackTrace: stackTrace, context: '读取课堂回放本地进度失败');
    }
  }

  /// Called by transcript/PPT/summary time actions.
  Future<void> seekToSeconds(int seconds) async {
    if (_released) return;
    final position = Duration(seconds: seconds < 0 ? 0 : seconds);
    final status = _coordinator.status;
    if (status == ClassroomPlaybackStatus.idle ||
        status == ClassroomPlaybackStatus.error) {
      await _coordinator.start(initialPosition: position);
    } else {
      await _coordinator.seekTo(position);
    }
  }

  Future<void> seekToMilliseconds(int milliseconds) =>
      seekToSeconds(milliseconds ~/ 1000);

  Future<void> _setSpeed(double speed) async {
    await _coordinator.setSpeed(speed);
    widget.onSpeedChanged?.call(_coordinator.speed);
  }

  Future<void> _openFullscreen() async {
    final done = _fullscreenDone = Completer<void>();
    _ownerRoute = ModalRoute.of(context);
    setState(() => _fullscreen = true);
    try {
      if (!mounted) return;
      await pushClassroomFullscreenPage(
        context,
        onExit: _coordinator.closeSecondary,
        builder:
            (context) => _ClassroomPlaybackFullscreenPage(
              coordinator: _coordinator,
              nextOverlay: _nextOverlay(),
              onSpeed: (speed) => unawaited(_setSpeed(speed)),
              onOpenSchoolPage: widget.onOpenSchoolPage,
            ),
      );
    } finally {
      _ownerRoute = null;
      if (mounted) setState(() => _fullscreen = false);
      done.complete();
    }
  }

  Widget _nextOverlay() => ValueListenableBuilder<int?>(
    valueListenable: _nextCountdown,
    builder:
        (context, remaining, _) =>
            remaining == null
                ? const SizedBox.shrink()
                : ColoredBox(
                  color: Colors.black87,
                  child: Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '$remaining秒后自动续播下一节',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                            ),
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 12,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [
                              FilledButton(
                                onPressed: () => unawaited(_playNext()),
                                child: const Text('立即播放'),
                              ),
                              TextButton(
                                onPressed: _cancelNext,
                                child: const Text(
                                  '不播放',
                                  style: TextStyle(color: Colors.white),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
  );

  double get _effectiveSpeed =>
      widget.initialSpeed != 1 ? widget.initialSpeed : _coordinator.speed;

  @override
  Widget build(BuildContext context) {
    if (_released) return const SizedBox.shrink();
    if (_fullscreen) {
      return _VideoPlaceholder(
        speed: _effectiveSpeed,
        child: const SizedBox.shrink(),
      );
    }
    final coordinator = _coordinator;
    return ListenableBuilder(
      listenable: coordinator,
      builder: (context, _) {
        final speed =
            coordinator.status == ClassroomPlaybackStatus.idle
                ? _effectiveSpeed
                : coordinator.speed;
        switch (coordinator.status) {
          case ClassroomPlaybackStatus.idle:
            return _IdleCard(
              savedPosition: _savedPosition,
              speed: speed,
              onPlay: () => unawaited(coordinator.start()),
            );
          case ClassroomPlaybackStatus.loading:
            return _PlaybackLoadingCard(speed: speed);
          case ClassroomPlaybackStatus.error:
            return _VideoPlaceholder(
              speed: speed,
              child: ClassroomPlayerFailureView(
                message: coordinator.errorMessage ?? '回放暂不可用',
                onRetry: () => unawaited(coordinator.retry()),
                onOpenSchoolPage: widget.onOpenSchoolPage,
              ),
            );
          case ClassroomPlaybackStatus.ready:
            if (coordinator.sources.isEmpty) {
              return _VideoPlaceholder(
                speed: speed,
                child: ClassroomPlayerFailureView(
                  message: '暂无可播放视角',
                  onRetry: () => unawaited(coordinator.retry()),
                  onOpenSchoolPage: widget.onOpenSchoolPage,
                ),
              );
            }
            return _PlaybackStage(
              coordinator: coordinator,
              onOpenFullscreen: _openFullscreen,
              onSpeed: (speed) => unawaited(_setSpeed(speed)),
              nextOverlay: _nextOverlay(),
            );
        }
      },
    );
  }
}

class _IdleCard extends StatelessWidget {
  const _IdleCard({
    required this.savedPosition,
    required this.onPlay,
    this.speed = 1,
  });
  final Duration? savedPosition;
  final VoidCallback onPlay;
  final double speed;

  @override
  Widget build(BuildContext context) => _VideoPlaceholder(
    speed: speed,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        FilledButton.icon(
          onPressed: onPlay,
          icon: const Icon(Icons.play_arrow_rounded),
          label: Text(savedPosition == null ? '观看回放' : '继续观看'),
        ),
        if (savedPosition != null) ...[
          const SizedBox(height: 8),
          Text(
            '上次看到 ${_formatPlaybackDuration(savedPosition!)}',
            style: const TextStyle(color: Colors.white70),
          ),
        ],
      ],
    ),
  );
}

class _VideoPlaceholder extends StatelessWidget {
  const _VideoPlaceholder({required this.child, this.speed = 1});
  final Widget child;
  final double speed;
  @override
  Widget build(BuildContext context) => ClassroomPlayerPlaceholder(
    toolbar: Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: null,
              icon: const Icon(Icons.video_settings_outlined, size: 20),
              label: const Text('视角'),
            ),
          ),
        ),
        TextButton(
          onPressed: null,
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 10),
          ),
          child: Text(_playbackSpeedLabel(speed)),
        ),
        const IconButton(
          tooltip: '静音',
          onPressed: null,
          icon: Icon(Icons.volume_up),
        ),
        const IconButton(
          tooltip: '全屏',
          onPressed: null,
          icon: Icon(Icons.fullscreen),
        ),
      ],
    ),
    child: child,
  );
}

class _PlaybackLoadingCard extends StatelessWidget {
  const _PlaybackLoadingCard({this.speed = 1});
  final double speed;

  @override
  Widget build(BuildContext context) => _VideoPlaceholder(
    speed: speed,
    child: const Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        SizedBox(height: 12),
        Text('正在准备回放…', style: TextStyle(color: Colors.white70)),
      ],
    ),
  );
}

class _PlaybackStage extends StatefulWidget {
  const _PlaybackStage({
    required this.coordinator,
    required this.onOpenFullscreen,
    required this.onSpeed,
    this.fullscreen = false,
    this.onExitFullscreen,
    this.nextOverlay,
  });
  final ClassroomPlaybackCoordinator coordinator;
  final VoidCallback onOpenFullscreen;
  final ValueChanged<double> onSpeed;
  final bool fullscreen;
  final VoidCallback? onExitFullscreen;
  final Widget? nextOverlay;

  @override
  State<_PlaybackStage> createState() => _PlaybackStageState();
}

class _PlaybackStageState extends State<_PlaybackStage> {
  ClassroomPlaybackCoordinator get coordinator => widget.coordinator;
  bool get fullscreen => widget.fullscreen;
  VoidCallback get onOpenFullscreen => widget.onOpenFullscreen;
  VoidCallback? get onExitFullscreen => widget.onExitFullscreen;
  Widget? get nextOverlay => widget.nextOverlay;

  Timer? _hideControls;
  bool _controlsVisible = false;
  ClassroomDualLayout _layout = ClassroomDualLayout.inset;
  final _insetGeometry = ClassroomInsetGeometry();
  double _splitFraction = .5;

  void _revealControls() {
    _hideControls?.cancel();
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _hideControls = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _controlsVisible = false);
    });
  }

  @override
  void dispose() {
    _hideControls?.cancel();
    super.dispose();
  }

  Future<void> _showViews(BuildContext context) async {
    _hideControls?.cancel();
    await showClassroomPlayerViewSettings<void>(
      context: context,
      fullscreen: fullscreen,
      builder:
          (context) => StatefulBuilder(
            builder:
                (context, updatePanel) => ListenableBuilder(
                  listenable: coordinator,
                  builder:
                      (context, _) => ClassroomPlayerViewSettings(
                        fullscreen: fullscreen,
                        dual: coordinator.dualEnabled,
                        split: _layout == ClassroomDualLayout.split,
                        mainChoices: [
                          for (final source in coordinator.sources)
                            (
                              id: source.vodId.toString(),
                              label: source.viewName,
                            ),
                        ],
                        secondaryChoices: [
                          for (final source in coordinator.secondaryCandidates)
                            (
                              id: source.vodId.toString(),
                              label: source.viewName,
                            ),
                        ],
                        mainId: coordinator.mainSource?.vodId.toString(),
                        secondaryId:
                            coordinator.secondarySource?.vodId.toString(),
                        onDual: (dual) async {
                          if (dual != coordinator.dualEnabled) {
                            await coordinator.toggleDual();
                          }
                        },
                        onSplit: (split) {
                          setState(
                            () =>
                                _layout =
                                    split
                                        ? ClassroomDualLayout.split
                                        : ClassroomDualLayout.inset,
                          );
                          updatePanel(() {});
                        },
                        onMain: (id) async {
                          await coordinator.setMainView(
                            coordinator.sources.firstWhere(
                              (source) => source.vodId.toString() == id,
                            ),
                          );
                          return coordinator.mainSource?.vodId.toString() == id;
                        },
                        onSecondary: (id) async {
                          await coordinator.setSecondaryView(
                            coordinator.secondaryCandidates.firstWhere(
                              (source) => source.vodId.toString() == id,
                            ),
                          );
                          return coordinator.secondarySource?.vodId
                                  .toString() ==
                              id;
                        },
                        onSwap: coordinator.swapViews,
                        secondaryAudio: coordinator.secondaryAudio,
                        onAudio: coordinator.selectAudio,
                        error: coordinator.errorMessage,
                      ),
                ),
          ),
    );
    if (mounted && fullscreen) _revealControls();
  }

  Future<void> _showSpeeds() async {
    _hideControls?.cancel();
    final chosen = await showClassroomPlayerSheet<double>(
      context: context,
      fullscreen: fullscreen,
      title: '倍速',
      icon: Icons.speed,
      key: const ValueKey('playback-speed-settings'),
      builder: (context) => _PlaybackSpeedPicker(selected: coordinator.speed),
    );
    if (chosen != null) widget.onSpeed(chosen);
    if (mounted && fullscreen) _revealControls();
  }

  @override
  Widget build(BuildContext context) {
    final main = coordinator.mainSession;
    if (main == null) return const SizedBox.shrink();
    final mainViewName = coordinator.mainSource?.viewName;
    final video = AspectRatio(
      aspectRatio: 16 / 9,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: Colors.black, child: main.buildView(context)),
          if (nextOverlay != null) Positioned.fill(child: nextOverlay!),
        ],
      ),
    );
    final toolbar = Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const ValueKey('playback-views'),
              onPressed: () => _showViews(context),
              icon: Icon(
                coordinator.dualEnabled
                    ? Icons.picture_in_picture_alt
                    : Icons.video_settings_outlined,
                size: 20,
              ),
              label: Text(
                mainViewName == null
                    ? '视角'
                    : '视角 · $mainViewName${coordinator.dualEnabled ? ' · 双画面' : ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
        Tooltip(
          message: '倍速',
          child: TextButton(
            key: const ValueKey('playback-speed'),
            onPressed: () => unawaited(_showSpeeds()),
            style: TextButton.styleFrom(
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            child: Text(_playbackSpeedLabel(coordinator.speed)),
          ),
        ),
        IconButton(
          tooltip: coordinator.isMuted ? '取消静音' : '静音',
          onPressed: () => unawaited(coordinator.toggleMute()),
          icon: Icon(coordinator.isMuted ? Icons.volume_off : Icons.volume_up),
        ),
        IconButton(
          tooltip: fullscreen ? '退出全屏' : '全屏',
          onPressed: fullscreen ? onExitFullscreen : onOpenFullscreen,
          icon: Icon(fullscreen ? Icons.fullscreen_exit : Icons.fullscreen),
        ),
      ],
    );
    if (fullscreen) {
      return Listener(
        key: const ValueKey('fullscreen-playback'),
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _revealControls(),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final secondary =
                coordinator.dualEnabled ? coordinator.secondarySession : null;
            final split =
                secondary != null && _layout == ClassroomDualLayout.split;
            final safe = MediaQuery.paddingOf(context);
            final available = Size(
              (constraints.maxWidth - safe.horizontal - 16).clamp(
                0,
                double.infinity,
              ),
              // Leave the progress and action rows reachable beneath the inset.
              (constraints.maxHeight - safe.vertical - 16 - 120).clamp(
                0,
                double.infinity,
              ),
            );
            final bottomControls = Stack(
              fit: StackFit.expand,
              children: [
                if (secondary != null && !split)
                  ClassroomPlayerInset(
                    geometry: _insetGeometry,
                    key: const ValueKey('playback-inset'),
                    bounds: Rect.fromLTWH(
                      safe.left + 8,
                      safe.top + 8,
                      available.width,
                      available.height,
                    ),
                    onInteractionStart: () => _hideControls?.cancel(),
                    onInteractionEnd: _revealControls,
                    child: _SecondaryView(
                      coordinator: coordinator,
                      session: secondary,
                    ),
                  ),
                if (split)
                  Positioned(
                    left: (constraints.maxWidth - 32) * _splitFraction,
                    top: constraints.maxHeight / 2 - 48,
                    height: 96,
                    width: 32,
                    child: ClassroomSplitDivider(
                      key: const ValueKey('playback-divider'),
                      fraction: _splitFraction,
                      totalWidth: constraints.maxWidth,
                      onChanged: (value) => setState(() => _splitFraction = value),
                      onInteractionStart: () => _hideControls?.cancel(),
                      onInteractionEnd: _revealControls,
                    ),
                  ),
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Colors.transparent, Colors.black87],
                          ),
                        ),
                        child: SafeArea(
                          top: false,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: toolbar,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
            return Stack(
              fit: StackFit.expand,
              children: [
                main.buildFullscreenView(
                  context,
                  overlay:
                      split
                          ? ColoredBox(
                            color: Colors.black,
                            child: Row(
                              children: [
                                SizedBox(
                                  key: const ValueKey('playback-left-pane'),
                                  width:
                                      (constraints.maxWidth - 32) *
                                      _splitFraction,
                                  child: main.buildVideoSurface(context),
                                ),
                                const SizedBox(width: 32),
                                Expanded(
                                  child: _SecondaryView(
                                    coordinator: coordinator,
                                    session: secondary,
                                  ),
                                ),
                              ],
                            ),
                          )
                          : const SizedBox.shrink(),
                  bottomControls: bottomControls,
                ),
                if (nextOverlay != null) Positioned.fill(child: nextOverlay!),
              ],
            );
          },
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(borderRadius: BorderRadius.circular(12), child: video),
        toolbar,
      ],
    );
  }
}

class _SecondaryView extends StatelessWidget {
  const _SecondaryView({required this.coordinator, required this.session});
  final ClassroomPlaybackCoordinator coordinator;
  final ClassroomPlaybackSession session;
  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: '交换画面',
    child: GestureDetector(
      onTap: () => unawaited(coordinator.swapViews()),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              color: Colors.black,
              child: IgnorePointer(child: session.buildVideoSurface(context)),
            ),
            if (session.isEnded)
              const ColoredBox(
                color: Colors.black54,
                child: Center(
                  child: Icon(Icons.replay, color: Colors.white70, size: 20),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

class _ClassroomPlaybackFullscreenPage extends StatelessWidget {
  const _ClassroomPlaybackFullscreenPage({
    required this.coordinator,
    required this.nextOverlay,
    required this.onSpeed,
    required this.onOpenSchoolPage,
  });

  final ClassroomPlaybackCoordinator coordinator;
  final Widget nextOverlay;
  final ValueChanged<double> onSpeed;
  final VoidCallback onOpenSchoolPage;

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: buildClassroomFullscreenTheme(context),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: ListenableBuilder(
          listenable: coordinator,
          builder: (context, _) {
            if (coordinator.status != ClassroomPlaybackStatus.ready ||
                coordinator.mainSession == null) {
              return SafeArea(
                child: Stack(
                  children: [
                    Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child:
                            coordinator.status ==
                                    ClassroomPlaybackStatus.loading
                                ? const CircularProgressIndicator(
                                  strokeWidth: 2,
                                  semanticsLabel: '正在准备回放',
                                )
                                : ClassroomPlayerFailureView(
                                  message:
                                      coordinator.errorMessage ?? '回放暂不可用',
                                  onRetry: () => unawaited(coordinator.retry()),
                                  onOpenSchoolPage: onOpenSchoolPage,
                                ),
                      ),
                    ),
                    Positioned(
                      bottom: 0,
                      right: 8,
                      child: IconButton(
                        tooltip: '退出全屏',
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.fullscreen_exit),
                      ),
                    ),
                  ],
                ),
              );
            }
            return _PlaybackStage(
              coordinator: coordinator,
              onOpenFullscreen: () {},
              onSpeed: onSpeed,
              fullscreen: true,
              onExitFullscreen: () => Navigator.of(context).pop(),
              nextOverlay: nextOverlay,
            );
          },
        ),
      ),
    );
  }
}

/// Value label for the speed control: `1×`, `1.25×`.
String _playbackSpeedLabel(double speed) {
  final text =
      speed == speed.roundToDouble()
          ? speed.toStringAsFixed(0)
          : speed.toString();
  return '$text×';
}

class _PlaybackSpeedPicker extends StatelessWidget {
  const _PlaybackSpeedPicker({required this.selected});

  final double selected;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final speed in classroomPlaybackSpeeds)
              AppSelectionTile(
                key: ValueKey('playback-speed-${_playbackSpeedLabel(speed)}'),
                title: Text(_playbackSpeedLabel(speed)),
                selected: speed == selected,
                onTap: () => Navigator.pop(context, speed),
              ),
          ],
        ),
      ),
    );
  }
}

String _formatPlaybackDuration(Duration duration) {
  final seconds = duration.inSeconds < 0 ? 0 : duration.inSeconds;
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final remaining = seconds % 60;
  if (hours > 0) {
    return '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${remaining.toString().padLeft(2, '0')}';
  }
  return '${minutes.toString().padLeft(2, '0')}:${remaining.toString().padLeft(2, '0')}';
}
