import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/auth_service.dart';
import 'classroom_live_engine.dart';
import 'classroom_player_inset.dart';
import 'classroom_player_shared.dart';
import 'classroom_player_view_settings.dart';
import 'classroom_recording_repository.dart';

/// Native Android live surface. It only requests media sources after the user
/// taps play; the school page remains the fallback for unavailable streams.
class CourseRecordLivePanel extends StatefulWidget {
  const CourseRecordLivePanel({
    super.key,
    required this.lesson,
    required this.repository,
    required this.onOpenSchoolPage,
    this.coordinator,
  });

  final ClassroomLesson lesson;
  final ClassroomRecordingRepository repository;
  final VoidCallback onOpenSchoolPage;

  /// Test seam. Production panels create their own coordinator.
  final ClassroomLiveCoordinator? coordinator;

  @override
  State<CourseRecordLivePanel> createState() => _CourseRecordLivePanelState();
}

class _CourseRecordLivePanelState extends State<CourseRecordLivePanel>
    with WidgetsBindingObserver {
  late final ClassroomLiveCoordinator _coordinator;
  bool _fullscreen = false;
  bool _released = false;
  ModalRoute<dynamic>? _ownerRoute;

  @override
  void initState() {
    super.initState();
    _coordinator =
        widget.coordinator ??
        ClassroomLiveCoordinator(
          loadSources: () => widget.repository.liveSources(widget.lesson.id),
          loadLinkSources:
              (link) =>
                  widget.repository.liveSources(widget.lesson.id, link: link),
          loadLinks: widget.repository.liveLinks,
        );
    AuthService.identityRevisionNotifier.addListener(_onIdentityChanged);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    AuthService.identityRevisionNotifier.removeListener(_onIdentityChanged);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_coordinator.shutdown());
    super.dispose();
  }

  void _onIdentityChanged() {
    if (_released) return;
    _released = true;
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
      unawaited(_coordinator.handleAppBackground());
    } else if (state == AppLifecycleState.resumed) {
      _coordinator.handleAppForeground();
    }
  }

  Future<void> _openFullscreen() async {
    _ownerRoute = ModalRoute.of(context);
    setState(() => _fullscreen = true);
    try {
      if (!mounted) return;
      await pushClassroomFullscreenPage(
        context,
        onExit: _coordinator.closeSecondary,
        builder:
            (context) => _ClassroomLiveFullscreenPage(
              coordinator: _coordinator,
              onOpenSchoolPage: widget.onOpenSchoolPage,
            ),
      );
    } finally {
      _ownerRoute = null;
      if (mounted) setState(() => _fullscreen = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_released) return const SizedBox.shrink();
    if (_fullscreen) {
      return const _LivePlaceholder(child: SizedBox.shrink());
    }
    final coordinator = _coordinator;
    return ListenableBuilder(
      listenable: coordinator,
      builder: (context, _) {
        switch (coordinator.status) {
          case ClassroomLiveStatus.idle:
            return _LivePlaceholder(
              child: FilledButton.icon(
                onPressed: () => unawaited(coordinator.start()),
                icon: const Icon(Icons.play_arrow_rounded),
                label: const Text('观看直播'),
              ),
            );
          case ClassroomLiveStatus.loading:
            return const _LivePlaceholder(child: _LiveConnecting());
          case ClassroomLiveStatus.error:
            return _LivePlaceholder(
              child: ClassroomPlayerFailureView(
                message: coordinator.errorMessage ?? '直播暂不可用',
                onRetry: () => unawaited(coordinator.retry()),
                onOpenSchoolPage: widget.onOpenSchoolPage,
              ),
            );
          case ClassroomLiveStatus.ready:
            return _LiveStage(
              coordinator: coordinator,
              onOpenFullscreen: _openFullscreen,
            );
        }
      },
    );
  }
}

class _LivePlaceholder extends StatelessWidget {
  const _LivePlaceholder({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      ClassroomPlayerPlaceholder(toolbar: const _LiveToolbar(), child: child);
}

class _LiveConnecting extends StatelessWidget {
  const _LiveConnecting();
  @override
  Widget build(BuildContext context) => const SizedBox(
    width: 24,
    height: 24,
    child: CircularProgressIndicator(strokeWidth: 2, semanticsLabel: '正在连接直播'),
  );
}

class _LiveToolbar extends StatelessWidget {
  const _LiveToolbar({
    this.viewName,
    this.dual = false,
    this.onViews,
    this.onFullscreen,
    this.onMute,
    this.muted = false,
    this.fullscreen = false,
  });
  final String? viewName;
  final bool dual;
  final VoidCallback? onViews;
  final VoidCallback? onFullscreen;
  final VoidCallback? onMute;
  final bool muted;
  final bool fullscreen;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey('live-views'),
            onPressed: onViews,
            icon: Icon(
              dual
                  ? Icons.picture_in_picture_alt
                  : Icons.video_settings_outlined,
              size: 20,
            ),
            label: Text(
              viewName == null
                  ? '视角'
                  : '视角 · $viewName${dual ? ' · 双画面' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
      IconButton(
        tooltip: muted ? '取消静音' : '静音',
        onPressed: onMute,
        icon: Icon(muted ? Icons.volume_off : Icons.volume_up),
      ),
      IconButton(
        tooltip: fullscreen ? '退出全屏' : '全屏',
        onPressed: onFullscreen,
        icon: Icon(fullscreen ? Icons.fullscreen_exit : Icons.fullscreen),
      ),
    ],
  );
}

class _LiveStage extends StatefulWidget {
  const _LiveStage({
    required this.coordinator,
    required this.onOpenFullscreen,
    this.fullscreen = false,
    this.onExitFullscreen,
  });
  final ClassroomLiveCoordinator coordinator;
  final VoidCallback onOpenFullscreen;
  final bool fullscreen;
  final VoidCallback? onExitFullscreen;
  @override
  State<_LiveStage> createState() => _LiveStageState();
}

class _LiveStageState extends State<_LiveStage> {
  ClassroomLiveCoordinator get coordinator => widget.coordinator;
  bool _controlsVisible = false;
  Timer? _hideControls;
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
      fullscreen: widget.fullscreen,
      builder:
          (context) => StatefulBuilder(
            builder:
                (context, updatePanel) => ListenableBuilder(
                  listenable: coordinator,
                  builder:
                      (context, _) => ClassroomPlayerViewSettings(
                        fullscreen: widget.fullscreen,
                        dual:
                            coordinator.dualEnabled ||
                            coordinator.openingSecondary,
                        split: _layout == ClassroomDualLayout.split,
                        mainChoices: [
                          for (final source in coordinator.sources)
                            (
                              id: source.viewNumber.toString(),
                              label: source.viewName,
                            ),
                        ],
                        secondaryChoices: [
                          for (final source in coordinator.secondaryCandidates)
                            (
                              id: source.viewNumber.toString(),
                              label: source.viewName,
                            ),
                        ],
                        mainId: coordinator.source?.viewNumber.toString(),
                        secondaryId:
                            coordinator.secondarySource?.viewNumber.toString(),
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
                          await coordinator.setView(
                            coordinator.sources.firstWhere(
                              (source) => source.viewNumber.toString() == id,
                            ),
                          );
                          return coordinator.source?.viewNumber.toString() ==
                              id;
                        },
                        onSecondary: (id) async {
                          await coordinator.setSecondaryView(
                            coordinator.secondaryCandidates.firstWhere(
                              (source) => source.viewNumber.toString() == id,
                            ),
                          );
                          return coordinator.secondarySource?.viewNumber
                                  .toString() ==
                              id;
                        },
                        onSwap: coordinator.swapViews,
                        secondaryAudio: coordinator.secondaryAudio,
                        onAudio: coordinator.selectAudio,
                        error: coordinator.errorMessage,
                        busy:
                            coordinator.switchingView ||
                            coordinator.openingSecondary ||
                            coordinator.switchingLink,
                        linkChoices:
                            coordinator.canSwitchLink
                                ? [
                                  for (final link in coordinator.links)
                                    (
                                      id: link.name,
                                      label: link.name.toUpperCase(),
                                    ),
                                ]
                                : const [],
                        linkId: coordinator.link.name,
                        onLink: (id) async {
                          await coordinator.setLink(
                            ClassroomLiveLink.values.byName(id),
                          );
                          return coordinator.link.name == id;
                        },
                      ),
                ),
          ),
    );
    if (mounted) _revealControls();
  }

  Widget _pictures(BuildContext context, ClassroomLiveSession main) {
    Widget picture(ClassroomLiveSession session) => Center(
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: session.buildView(context),
      ),
    );
    final secondary = widget.fullscreen ? coordinator.secondarySession : null;
    if (secondary == null) {
      return ColoredBox(color: Colors.black, child: picture(main));
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        if (_layout == ClassroomDualLayout.split) {
          return ColoredBox(
            color: Colors.black,
            child: Row(
              children: [
                SizedBox(
                  key: const ValueKey('live-left-pane'),
                  width: (constraints.maxWidth - 32) * _splitFraction,
                  child: picture(main),
                ),
                ClassroomSplitDivider(
                  key: const ValueKey('live-divider'),
                  fraction: _splitFraction,
                  totalWidth: constraints.maxWidth,
                  onChanged: (value) => setState(() => _splitFraction = value),
                  onInteractionStart: () => _hideControls?.cancel(),
                  onInteractionEnd: _revealControls,
                ),
                Expanded(child: picture(secondary)),
              ],
            ),
          );
        }
        final safe = MediaQuery.paddingOf(context);
        final width = (constraints.maxWidth - safe.horizontal - 16).clamp(
          0.0,
          double.infinity,
        );
        final height = (constraints.maxHeight - safe.vertical - 72).clamp(
          0.0,
          double.infinity,
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: Colors.black, child: picture(main)),
            ClassroomPlayerInset(
              geometry: _insetGeometry,
              key: const ValueKey('live-inset'),
              bounds: Rect.fromLTWH(safe.left + 8, safe.top + 8, width, height),
              onInteractionStart: () => _hideControls?.cancel(),
              onInteractionEnd: _revealControls,
              child: Semantics(
                button: true,
                label: '交换画面',
                child: GestureDetector(
                  onTap: () => unawaited(coordinator.swapViews()),
                  child: ColoredBox(
                    color: Colors.black,
                    child: picture(secondary),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = coordinator.session;
    if (session == null) return const SizedBox.shrink();
    final fullscreen = widget.fullscreen;
    final visible = _controlsVisible || !coordinator.isPlaying;
    final toolbar = _LiveToolbar(
      viewName: coordinator.source?.viewName,
      dual: coordinator.dualEnabled,
      onViews: () => unawaited(_showViews(context)),
      onMute: () => unawaited(coordinator.toggleMute()),
      muted: coordinator.isMuted,
      fullscreen: fullscreen,
      onFullscreen:
          fullscreen ? widget.onExitFullscreen : widget.onOpenFullscreen,
    );
    final surface = Listener(
      key: ValueKey(fullscreen ? 'fullscreen-live' : 'inline-live'),
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _revealControls(),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _pictures(context, session),
          if (coordinator.switchingView)
            const Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: LinearProgressIndicator(semanticsLabel: '切换画面'),
            ),
          if (coordinator.isBuffering) const Center(child: _LiveConnecting()),
          IgnorePointer(
            key: const ValueKey('live-controls-visibility'),
            ignoring: !visible,
            child: AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Positioned(
                    top: 12,
                    left: 12,
                    child:
                        fullscreen
                            ? SafeArea(
                              bottom: false,
                              child: _LiveBadge(paused: !coordinator.isPlaying),
                            )
                            : _LiveBadge(paused: !coordinator.isPlaying),
                  ),
                  if (!coordinator.isBuffering)
                    Align(
                      alignment:
                          fullscreen &&
                                  coordinator.dualEnabled &&
                                  _layout == ClassroomDualLayout.split
                              ? Alignment(_splitFraction - 1, 0)
                              : Alignment.center,
                      child: IconButton.filled(
                        tooltip: coordinator.isPlaying ? '暂停' : '播放',
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black54,
                          foregroundColor: Colors.white,
                          fixedSize: const Size(56, 56),
                        ),
                        iconSize: 32,
                        onPressed: () => unawaited(coordinator.togglePlay()),
                        icon: Icon(
                          coordinator.isPlaying
                              ? Icons.pause
                              : Icons.play_arrow_rounded,
                        ),
                      ),
                    ),
                  if (fullscreen)
                    Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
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
                ],
              ),
            ),
          ),
        ],
      ),
    );
    if (fullscreen) return surface;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: AspectRatio(aspectRatio: 16 / 9, child: surface),
        ),
        toolbar,
      ],
    );
  }
}

class _LiveBadge extends StatelessWidget {
  const _LiveBadge({required this.paused});
  final bool paused;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.circle,
              size: 8,
              color: paused ? Colors.white54 : Colors.redAccent,
            ),
            const SizedBox(width: 6),
            Text(
              paused ? '已暂停' : '直播中',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ClassroomLiveFullscreenPage extends StatelessWidget {
  const _ClassroomLiveFullscreenPage({
    required this.coordinator,
    required this.onOpenSchoolPage,
  });

  final ClassroomLiveCoordinator coordinator;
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
            if (coordinator.status != ClassroomLiveStatus.ready ||
                coordinator.session == null) {
              return SafeArea(
                child: Stack(
                  children: [
                    Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child:
                            coordinator.isLoading
                                ? const _LiveConnecting()
                                : ClassroomPlayerFailureView(
                                  message: coordinator.errorMessage ?? '直播暂不可用',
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
            return _LiveStage(
              coordinator: coordinator,
              onOpenFullscreen: () {},
              fullscreen: true,
              onExitFullscreen: () => Navigator.of(context).pop(),
            );
          },
        ),
      ),
    );
  }
}
