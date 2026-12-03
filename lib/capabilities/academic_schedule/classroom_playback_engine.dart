import 'dart:async';

import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/usage_analytics_service.dart';
import 'classroom_playback_store.dart';
import 'classroom_player_shared.dart';
import 'classroom_recording_repository.dart';

typedef ClassroomPlaybackSourceLoader =
    Future<List<ClassroomPlaybackSource>> Function();
typedef ClassroomPlaybackSessionFactory =
    Future<ClassroomPlaybackSession> Function(ClassroomPlaybackSource source);

enum ClassroomPlaybackStatus { idle, loading, ready, error }

/// Replay speeds the panel offers, slowest first. Replay is the only phase with
/// a speed contract; live keeps 1x because it has no timeline to slow down.
const List<double> classroomPlaybackSpeeds = [.5, .75, 1, 1.25, 1.5, 2];

double _normalizeSpeed(double speed) {
  for (final candidate in classroomPlaybackSpeeds) {
    if ((candidate - speed).abs() < .001) return candidate;
  }
  return 1;
}

/// One decoded video stream. The real implementation wraps video_player and
/// Chewie; tests use in-memory fakes.
abstract class ClassroomPlaybackSession extends ChangeNotifier {
  bool get isPlaying;
  bool get isBuffering;
  bool get isEnded;
  bool get hasError;
  Duration get position;
  Duration get duration;
  double get speed;

  Future<void> initialize();
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration position);
  Future<void> setSpeed(double speed);
  Future<void> setVolume(double volume);
  Widget buildView(BuildContext context);

  /// Fullscreen composition shares the same decoded stream and playback state.
  Widget buildFullscreenView(
    BuildContext context, {
    required Widget overlay,
    required Widget bottomControls,
  }) => Stack(
    fit: StackFit.expand,
    children: [buildView(context), overlay, bottomControls],
  );

  /// A passive picture for the inset view; no second set of player controls.
  Widget buildVideoSurface(BuildContext context) => buildView(context);
  Future<void> close();
}

class VideoClassroomPlaybackSession extends ClassroomPlaybackSession {
  VideoClassroomPlaybackSession(this.source);

  final ClassroomPlaybackSource source;
  static const _initTimeout = Duration(seconds: 15);

  VideoPlayerController? _video;
  ChewieController? _chewie;
  bool _closed = false;
  bool? _lastPlaying;
  bool? _lastBuffering;
  bool? _lastEnded;
  bool? _lastError;
  double? _lastSpeed;
  Duration _lastPosition = Duration.zero;

  @override
  bool get isPlaying => _video?.value.isPlaying ?? false;

  @override
  bool get isBuffering => _video?.value.isBuffering ?? false;

  @override
  bool get isEnded =>
      _video?.value.isCompleted == true ||
      (duration > Duration.zero && position >= duration);

  @override
  bool get hasError => _video?.value.hasError ?? false;

  @override
  Duration get position => _video?.value.position ?? Duration.zero;

  @override
  Duration get duration {
    final value = _video?.value.duration ?? Duration.zero;
    return value > Duration.zero ? value : source.duration;
  }

  @override
  double get speed => _video?.value.playbackSpeed ?? 1;

  @override
  Future<void> initialize() async {
    final video = VideoPlayerController.networkUrl(
      source.uri,
      httpHeaders: ClassroomRecordingRepository.mediaHeaders,
      // Each classroom picture must coexist without stealing focus from its peer.
      videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
    );
    _video = video;
    video.addListener(_onVideoChanged);
    try {
      await video.initialize().timeout(_initTimeout);
      await video.setVolume(0);
      _chewie = ChewieController(
        videoPlayerController: video,
        autoInitialize: false,
        autoPlay: false,
        looping: false,
        allowFullScreen: false,
        allowMuting: false,
        // The panel owns the replay speed control; Chewie's own menu is an
        // English-labelled second entry point with bare numbers.
        allowPlaybackSpeedChanging: false,
        showOptions: false,
        allowedScreenSleep: true,
        showControlsOnInitialize: false,
        overlay: Builder(
          builder:
              (context) =>
                  _PlaybackPresentation.maybeOf(context)?.overlay ??
                  const SizedBox.shrink(),
        ),
        customControls: Builder(
          builder: (context) {
            final presentation = _PlaybackPresentation.maybeOf(context);
            const controls = MaterialControls();
            if (presentation == null) return controls;
            final safe = MediaQuery.paddingOf(context);
            return Stack(
              fit: StackFit.expand,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    safe.left,
                    safe.top,
                    safe.right,
                    48 + safe.bottom,
                  ),
                  child: controls,
                ),
                presentation.bottomControls,
              ],
            );
          },
        ),
        placeholder: const ColoredBox(color: Colors.black),
        errorBuilder:
            (context, message) => const Center(
              child: Text('回放加载失败，请重试。', style: TextStyle(color: Colors.white)),
            ),
      );
      _syncState(force: true);
    } catch (_) {
      _syncState(force: true);
      rethrow;
    }
  }

  void _onVideoChanged() {
    if (_closed) return;
    final currentPosition = position;
    final jumped =
        (currentPosition - _lastPosition).abs() >
        const Duration(milliseconds: 1500);
    _lastPosition = currentPosition;
    _syncState(force: jumped);
  }

  void _syncState({bool force = false}) {
    if (_closed) return;
    final playing = isPlaying;
    final buffering = isBuffering;
    final ended = isEnded;
    final error = hasError;
    final currentSpeed = speed;
    final changed =
        force ||
        playing != _lastPlaying ||
        buffering != _lastBuffering ||
        ended != _lastEnded ||
        error != _lastError ||
        currentSpeed != _lastSpeed;
    if (!changed) return;
    _lastPlaying = playing;
    _lastBuffering = buffering;
    _lastEnded = ended;
    _lastError = error;
    _lastSpeed = currentSpeed;
    notifyListeners();
  }

  @override
  Future<void> play() async => _video?.play();

  @override
  Future<void> pause() async => _video?.pause();

  @override
  Future<void> seekTo(Duration position) async {
    final video = _video;
    if (video == null) return;
    final target = _clamp(position, duration);
    await video.seekTo(target);
  }

  @override
  Future<void> setSpeed(double speed) async {
    final video = _video;
    if (video == null) return;
    await video.setPlaybackSpeed(speed);
  }

  @override
  Future<void> setVolume(double volume) async {
    final video = _video;
    if (video == null) return;
    await video.setVolume(volume.clamp(0.0, 1.0));
  }

  @override
  Widget buildView(BuildContext context) {
    final chewie = _chewie;
    if (chewie == null) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    return Chewie(controller: chewie);
  }

  @override
  Widget buildVideoSurface(BuildContext context) {
    final video = _video;
    return video == null
        ? const ColoredBox(color: Colors.black)
        : Center(
          child: AspectRatio(
            aspectRatio: video.value.aspectRatio,
            child: VideoPlayer(video),
          ),
        );
  }

  @override
  Widget buildFullscreenView(
    BuildContext context, {
    required Widget overlay,
    required Widget bottomControls,
  }) => _PlaybackPresentation(
    overlay: overlay,
    bottomControls: bottomControls,
    child: buildView(context),
  );

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final video = _video;
    _video = null;
    video?.removeListener(_onVideoChanged);
    _chewie?.dispose();
    _chewie = null;
    try {
      await video?.dispose();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '释放课堂回放播放器失败');
    }
    super.dispose();
  }
}

class _PlaybackPresentation extends InheritedWidget {
  const _PlaybackPresentation({
    required this.overlay,
    required this.bottomControls,
    required super.child,
  });
  final Widget overlay;
  final Widget bottomControls;

  static _PlaybackPresentation? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_PlaybackPresentation>();

  @override
  bool updateShouldNotify(_PlaybackPresentation oldWidget) =>
      overlay != oldWidget.overlay ||
      bottomControls != oldWidget.bottomControls;
}

Duration _clamp(Duration value, Duration duration) {
  if (value < Duration.zero) return Duration.zero;
  if (duration > Duration.zero && value > duration) return duration;
  return value;
}

Future<ClassroomPlaybackSession> _defaultSessionFactory(
  ClassroomPlaybackSource source,
) async {
  final session = VideoClassroomPlaybackSession(source);
  try {
    await session.initialize();
    return session;
  } catch (_) {
    await session.close();
    rethrow;
  }
}

/// Coordinates one or two native players. The main picture is the clock;
/// the secondary picture follows play/pause/seek/speed and is
/// corrected only when it drifts beyond the configured threshold.
class ClassroomPlaybackCoordinator extends ChangeNotifier {
  ClassroomPlaybackCoordinator({
    required this.lessonId,
    required ClassroomPlaybackSourceLoader loadSources,
    required ClassroomPlaybackStore store,
    ClassroomPlaybackSessionFactory? sessionFactory,
    ClassroomWakelock? wakelock,
    bool enableTicker = true,
    DateTime Function()? now,
  }) : store = store.forCurrentIdentity(),
       _loadSources = loadSources,
       _sessionFactory = sessionFactory ?? _defaultSessionFactory,
       _wakelock = wakelock ?? const WakelockPlusClassroomWakelock(),
       _enableTicker = enableTicker,
       _now = now ?? DateTime.now;

  final String lessonId;
  final ClassroomPlaybackStore store;
  final ClassroomPlaybackSourceLoader _loadSources;
  final ClassroomPlaybackSessionFactory _sessionFactory;
  final ClassroomWakelock _wakelock;
  static const _tickInterval = Duration(milliseconds: 500);
  static const _driftThreshold = Duration(milliseconds: 500);
  static const _correctionInterval = Duration(seconds: 2);
  static const _progressSaveInterval = Duration(seconds: 5);
  static const _seekJumpThreshold = Duration(milliseconds: 1500);
  final bool _enableTicker;
  final DateTime Function() _now;

  ClassroomPlaybackStatus _status = ClassroomPlaybackStatus.idle;
  List<ClassroomPlaybackSource> _sources = const [];
  ClassroomPlaybackSession? _main;
  ClassroomPlaybackSession? _secondary;
  double _speed = 1;
  double get speed => _speed;
  bool _muted = false;
  bool get isMuted => _muted;
  Future<void> toggleMute() async {
    _muted = !_muted;
    await _applyAudio();
    _notify();
  }

  bool _secondaryAudio = false;
  bool get secondaryAudio => _secondaryAudio;

  Future<void> selectAudio(bool secondary) async {
    _secondaryAudio = secondary && _secondary != null;
    await _applyAudio();
    _notify();
  }

  Future<void> _applyAudio() async {
    await _main?.setVolume(0);
    await _secondary?.setVolume(0);
    if (!_muted) await (_secondaryAudio ? _secondary : _main)?.setVolume(1);
  }

  ClassroomPlaybackSource? _mainSource;
  ClassroomPlaybackSource? _secondarySource;
  String? _errorMessage;
  bool _refreshedOnce = false;
  bool _closed = false;
  bool _handlingError = false;
  bool _foreground = true;
  bool _playRequested = false;
  Timer? _ticker;
  bool _secondaryPausedForMainBuffer = false;
  DateTime? _lastCorrectionAt;
  DateTime? _lastProgressSaveAt;
  Duration _lastKnownPosition = Duration.zero;
  bool? _lastMainPlaying;
  Duration _lastObservedMainPosition = Duration.zero;
  bool? _notifiedPlaying;
  bool? _notifiedDual;
  bool? _notifiedEnded;
  bool? _notifiedSecondaryEnded;
  int _viewGeneration = 0;

  ClassroomPlaybackStatus get status => _status;
  List<ClassroomPlaybackSource> get sources => _sources;
  ClassroomPlaybackSource? get mainSource => _mainSource;
  ClassroomPlaybackSource? get secondarySource => _secondarySource;
  ClassroomPlaybackSession? get mainSession => _main;
  ClassroomPlaybackSession? get secondarySession => _secondary;
  bool get dualEnabled => _secondary != null;
  bool get isPlaying => _main?.isPlaying ?? false;
  String? get errorMessage => _errorMessage;

  List<ClassroomPlaybackSource> get secondaryCandidates => _sources
      .where((source) => source.vodId != _mainSource?.vodId)
      .toList(growable: false);

  ClassroomPlaybackSource? get preferredSecondarySource {
    final candidates = secondaryCandidates;
    for (final source in candidates) {
      if (source.isPpt) return source;
    }
    return candidates.isEmpty ? null : candidates.first;
  }

  Future<void> start({Duration? initialPosition, bool force = false}) async {
    if (_closed) return;
    if (_status == ClassroomPlaybackStatus.loading) return;
    if (_status == ClassroomPlaybackStatus.ready && !force) return;
    final operation = UsageAnalyticsService.beginOperation(
      UserOperationId.courseRecordPlayback,
    );
    if (force) {
      await _teardownSessions();
      _sources = const [];
      _mainSource = null;
      _secondarySource = null;
    }
    _status = ClassroomPlaybackStatus.loading;
    _errorMessage = null;
    _refreshedOnce = false;
    _playRequested = _foreground;
    _notify();
    try {
      await _startInternal(initialPosition);
      if (_closed) {
        operation.cancel();
      } else {
        operation.succeed();
      }
    } on ClassroomPlaybackSchoolPageRequired catch (error, stackTrace) {
      if (_closed) {
        operation.cancel();
        return;
      }
      AppLogger.error(error, stackTrace: stackTrace, context: '课堂回放需要网页确认');
      operation.fail(error);
      _fail(error.message);
    } catch (error, stackTrace) {
      if (_closed) {
        operation.cancel();
        return;
      }
      if (!_refreshedOnce) {
        _refreshedOnce = true;
        try {
          await _startInternal(initialPosition);
          if (_closed) {
            operation.cancel();
          } else {
            operation.succeed();
          }
          return;
        } catch (retryError, retryStack) {
          if (_closed) {
            operation.cancel();
            return;
          }
          AppLogger.error(
            retryError,
            stackTrace: retryStack,
            context: '准备课堂回放失败',
          );
          operation.fail(retryError);
          _fail(
            retryError is ClassroomRecordingException
                ? retryError.message
                : '暂时无法准备回放，请稍后重试。',
          );
          return;
        }
      }
      AppLogger.error(error, stackTrace: stackTrace, context: '准备课堂回放失败');
      operation.fail(error);
      _fail('暂时无法准备回放，请稍后重试。');
    }
  }

  Future<void> _startInternal(Duration? initialPosition) async {
    final loaded = await _loadSources();
    if (_closed) return;
    _sources = loaded;
    if (loaded.isEmpty) {
      _status = ClassroomPlaybackStatus.ready;
      _notify();
      return;
    }
    final mainSource = _pickDefaultMain(loaded);
    final main = await _createSession(mainSource, volume: _muted ? 0 : 1);
    if (_closed) {
      await main.close();
      return;
    }
    _main = main;
    _mainSource = mainSource;
    _attachMain(main);
    final saved = initialPosition ?? await _readResumePosition(main.duration);
    if (_closed || _main != main) return;
    final target = _clamp(saved ?? Duration.zero, main.duration);
    if (target > Duration.zero) {
      await main.seekTo(target);
      if (_closed || _main != main) return;
    }
    await main.setSpeed(_speed);
    if (!await _startMainIfAllowed(main, shouldPlay: true)) return;
    _status = ClassroomPlaybackStatus.ready;
    _lastKnownPosition = main.position;
    _lastObservedMainPosition = main.position;
    _lastMainPlaying = main.isPlaying;
    _notify();
  }

  Future<bool> _startMainIfAllowed(
    ClassroomPlaybackSession main, {
    required bool shouldPlay,
  }) async {
    if (_closed || _main != main) return false;
    if (shouldPlay && _foreground && _playRequested) {
      await main.play();
      if (_closed || _main != main) {
        await main.pause();
        await _wakelock.disable();
        return false;
      }
      if (!_foreground || !_playRequested) {
        await main.pause();
        await _wakelock.disable();
        return true;
      }
      await _wakelock.enable();
      if (_closed || _main != main) {
        await main.pause();
        await _wakelock.disable();
        return false;
      }
      if (!_foreground || !_playRequested) {
        await main.pause();
        await _wakelock.disable();
        return true;
      }
      _startTicker();
    } else {
      await _wakelock.disable();
    }
    return !_closed && _main == main;
  }

  ClassroomPlaybackSource _pickDefaultMain(
    List<ClassroomPlaybackSource> sources,
  ) => pickDefaultClassroomSource(
    sources,
    viewNumber: (source) => source.viewNumber,
    isTeacher: (source) => source.isTeacher,
  );

  Future<Duration?> _readResumePosition(Duration duration) async {
    try {
      final saved = await store.positionFor(lessonId);
      if (saved == null || saved <= const Duration(seconds: 3)) return null;
      if (duration > Duration.zero &&
          saved >= duration - const Duration(seconds: 2)) {
        return null;
      }
      return saved;
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '读取课堂回放本地进度失败');
      return null;
    }
  }

  Future<ClassroomPlaybackSession> _createSession(
    ClassroomPlaybackSource source, {
    required double volume,
    double speed = 1,
  }) async {
    final session = await _sessionFactory(source);
    await session.setVolume(volume);
    await session.setSpeed(speed);
    return session;
  }

  void _attachMain(ClassroomPlaybackSession session) {
    session.addListener(_onMainChanged);
  }

  void _detachMain(ClassroomPlaybackSession session) {
    session.removeListener(_onMainChanged);
  }

  void _attachSecondary(ClassroomPlaybackSession session) {
    session.addListener(_onSecondaryChanged);
  }

  void _detachSecondary(ClassroomPlaybackSession session) {
    session.removeListener(_onSecondaryChanged);
  }

  void _onSecondaryChanged() {
    if (_closed) return;
    final secondary = _secondary;
    if (secondary == null) return;
    if (secondary.hasError) {
      unawaited(Future<void>.microtask(_handlePlaybackError));
      return;
    }
    _notifyIfChanged();
  }

  void _onMainChanged() {
    if (_closed) return;
    final main = _main;
    if (main == null) return;
    if (main.hasError) {
      unawaited(Future<void>.microtask(_handlePlaybackError));
      return;
    }
    final secondary = _secondary;
    final playing = main.isPlaying;
    if (playing != _lastMainPlaying) {
      _lastMainPlaying = playing;
      if (playing) {
        unawaited(_wakelock.enable());
        _startTicker();
        if (secondary != null && !secondary.isEnded && !main.isBuffering) {
          unawaited(secondary.play());
        }
      } else {
        if (secondary != null) unawaited(secondary.pause());
        unawaited(_saveProgress(force: true));
        unawaited(_wakelock.disable());
      }
    }
    if (main.isBuffering) {
      if (secondary != null &&
          secondary.isPlaying &&
          !_secondaryPausedForMainBuffer) {
        _secondaryPausedForMainBuffer = true;
        unawaited(secondary.pause());
      }
    } else if (_secondaryPausedForMainBuffer) {
      _secondaryPausedForMainBuffer = false;
      if (secondary != null && main.isPlaying && !secondary.isEnded) {
        unawaited(secondary.play());
      }
    }
    if (main.speed != _speed) {
      unawaited(main.setSpeed(_speed));
    }
    if (secondary != null && secondary.speed != _speed) {
      unawaited(secondary.setSpeed(_speed));
    }
    final jump = (main.position - _lastObservedMainPosition).abs();
    if (jump > _seekJumpThreshold) {
      _lastObservedMainPosition = main.position;
      if (secondary != null && !secondary.isBuffering) {
        if (!secondary.isEnded) {
          unawaited(
            secondary.seekTo(_clamp(main.position, secondary.duration)),
          );
        } else if (main.position < secondary.duration) {
          unawaited(
            secondary.seekTo(_clamp(main.position, secondary.duration)),
          );
          if (main.isPlaying) unawaited(secondary.play());
        }
      }
    } else {
      _lastObservedMainPosition = main.position;
    }
    if (main.isEnded) {
      if (secondary != null) unawaited(secondary.pause());
      unawaited(_saveProgress(force: true, ended: true));
      unawaited(_wakelock.disable());
    }
    _notifyIfChanged();
  }

  void _startTicker() {
    if (!_enableTicker || _ticker != null || _closed) return;
    _ticker = Timer.periodic(_tickInterval, (_) => _tick());
  }

  void _tick() {
    if (_closed) return;
    final main = _main;
    if (main == null) return;
    if (main.hasError) {
      unawaited(Future<void>.microtask(_handlePlaybackError));
      return;
    }
    if (main.isEnded) {
      if (_secondary != null) unawaited(_secondary!.pause());
      unawaited(_saveProgress(force: true, ended: true));
      unawaited(_wakelock.disable());
      _notifyIfChanged();
      return;
    }
    if (!main.isPlaying) {
      _notifyIfChanged();
      return;
    }
    unawaited(_wakelock.enable());
    unawaited(_saveProgress());
    final secondary = _secondary;
    if (secondary != null) {
      if (main.isBuffering) {
        if (secondary.isPlaying && !_secondaryPausedForMainBuffer) {
          _secondaryPausedForMainBuffer = true;
          unawaited(secondary.pause());
        }
      } else {
        if (_secondaryPausedForMainBuffer) {
          _secondaryPausedForMainBuffer = false;
          if (!secondary.isEnded) unawaited(secondary.play());
        }
        if (secondary.isEnded) {
          if (main.position < secondary.duration - const Duration(seconds: 1)) {
            unawaited(
              secondary.seekTo(_clamp(main.position, secondary.duration)),
            );
            if (main.isPlaying) unawaited(secondary.play());
          }
        } else if (!secondary.isBuffering) {
          if (!secondary.isPlaying) unawaited(secondary.play());
          final now = _now();
          final last = _lastCorrectionAt;
          if (last == null || now.difference(last) >= _correctionInterval) {
            final drift = (main.position - secondary.position).abs();
            if (drift > _driftThreshold) {
              _lastCorrectionAt = now;
              unawaited(
                secondary.seekTo(_clamp(main.position, secondary.duration)),
              );
            }
          }
        }
      }
    }
    _notifyIfChanged();
  }

  Future<void> seekTo(Duration position) async {
    final main = _main;
    if (main == null) {
      await start(initialPosition: position);
      return;
    }
    final target = _clamp(position, main.duration);
    await main.seekTo(target);
    _lastObservedMainPosition = target;
    final secondary = _secondary;
    if (secondary != null) {
      if (target < secondary.duration) {
        await secondary.seekTo(_clamp(target, secondary.duration));
        if (main.isPlaying) await secondary.play();
      }
    }
    _lastCorrectionAt = _now();
    await _saveProgress(force: true);
    _notifyIfChanged();
  }

  /// Both pictures share one speed; the main picture stays the clock, so the
  /// secondary only follows it.
  Future<void> setSpeed(double speed) async {
    final normalized = _normalizeSpeed(speed);
    if (_speed == normalized) return;
    _speed = normalized;
    await _main?.setSpeed(normalized);
    final secondary = _secondary;
    if (secondary != null) await secondary.setSpeed(normalized);
    _notify();
  }

  Future<void> setMainView(ClassroomPlaybackSource source) async {
    if (_mainSource?.vodId == source.vodId) return;
    if (_secondarySource?.vodId == source.vodId) {
      await swapViews();
      return;
    }
    final oldMain = _main;
    if (oldMain == null) {
      await start();
      return;
    }
    final generation = ++_viewGeneration;
    final position = oldMain.position;
    final wasPlaying = oldMain.isPlaying;
    final speed = _speed;
    ClassroomPlaybackSession replacement;
    try {
      replacement = await _createSession(source, volume: 0, speed: speed);
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '切换课堂回放主画面失败');
      _showMessage('这个视角暂时无法播放，请选择其他画面');
      return;
    }
    if (_closed || generation != _viewGeneration || _main != oldMain) {
      await replacement.close();
      return;
    }
    _detachMain(oldMain);
    _main = replacement;
    _errorMessage = null;
    _mainSource = source;
    _attachMain(replacement);
    await oldMain.close();
    if (_closed || generation != _viewGeneration || _main != replacement) {
      return;
    }
    await _applyAudio();
    if (position > Duration.zero) await replacement.seekTo(position);
    if (_closed || generation != _viewGeneration || _main != replacement) {
      return;
    }
    if (wasPlaying && _foreground) {
      await replacement.play();
      if (_closed ||
          generation != _viewGeneration ||
          _main != replacement ||
          !_foreground) {
        await replacement.pause();
        return;
      }
    }
    _lastMainPlaying = replacement.isPlaying;
    _lastObservedMainPosition = replacement.position;
    _notify();
  }

  Future<void> setSecondaryView(ClassroomPlaybackSource source) async {
    if (_mainSource?.vodId == source.vodId) return;
    final main = _main;
    if (main == null) return;
    final generation = ++_viewGeneration;
    ClassroomPlaybackSession replacement;
    try {
      replacement = await _createSession(source, volume: 0, speed: _speed);
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '切换课堂回放副画面失败');
      _showMessage('副画面暂时不可用');
      return;
    }
    if (_closed || generation != _viewGeneration || _main != main) {
      await replacement.close();
      return;
    }
    final current = _secondary;
    try {
      await current?.setVolume(0);
    } catch (_) {
      await replacement.close();
      rethrow;
    }
    if (_closed || generation != _viewGeneration || _main != main) {
      await replacement.close();
      return;
    }
    _secondary = replacement;
    _errorMessage = null;
    _secondarySource = source;
    _attachSecondary(replacement);
    await _applyAudio();
    if (main.position > Duration.zero) {
      await replacement.seekTo(_clamp(main.position, replacement.duration));
    }
    if (main.isPlaying && !main.isBuffering && !replacement.isEnded) {
      await replacement.play();
    }
    if (_closed ||
        _secondary != replacement ||
        !main.isPlaying ||
        main.isBuffering) {
      await replacement.pause();
    }
    if (current != null) {
      _detachSecondary(current);
      await current.close();
    }
    _notify();
  }

  Future<void> toggleDual() async {
    if (_secondary != null) {
      await closeSecondary();
      return;
    }
    final candidate = preferredSecondarySource;
    if (candidate == null) return;
    await setSecondaryView(candidate);
  }

  Future<void> closeSecondary() async {
    ++_viewGeneration;
    final secondary = _secondary;
    if (secondary == null) return;
    _detachSecondary(secondary);
    _secondary = null;
    _secondarySource = null;
    _secondaryAudio = false;
    await secondary.setVolume(0);
    await _applyAudio();
    await secondary.close();
    _notify();
  }

  Future<void> swapViews() async {
    ++_viewGeneration;
    final main = _main;
    final secondary = _secondary;
    final mainSource = _mainSource;
    final secondarySource = _secondarySource;
    if (main == null ||
        secondary == null ||
        mainSource == null ||
        secondarySource == null) {
      return;
    }
    final position = main.position;
    final speed = _speed;
    final wasPlaying = main.isPlaying;
    if (position < secondary.duration) {
      await secondary.seekTo(_clamp(position, secondary.duration));
    }
    await main.setVolume(0);
    await secondary.setVolume(0);
    await secondary.setSpeed(speed);
    _detachMain(main);
    _detachSecondary(secondary);
    _main = secondary;
    _mainSource = secondarySource;
    _secondary = main;
    _secondarySource = mainSource;
    _attachMain(secondary);
    _attachSecondary(main);
    await _applyAudio();
    if (wasPlaying && !secondary.isEnded) {
      await secondary.play();
    }
    if (wasPlaying && !main.isEnded) {
      await main.play();
    } else {
      await main.pause();
    }
    _lastMainPlaying = secondary.isPlaying;
    _lastObservedMainPosition = secondary.position;
    _lastCorrectionAt = _now();
    _notify();
  }

  Future<void> handleAppBackground() async {
    _foreground = false;
    _playRequested = false;
    final main = _main;
    if (main == null) {
      await _wakelock.disable();
      return;
    }
    await main.pause();
    await _secondary?.pause();
    await _saveProgress(force: true);
    await _wakelock.disable();
    _notifyIfChanged();
  }

  void handleAppForeground() {
    _foreground = true;
  }

  Future<void> retry() async {
    if (_closed) return;
    final position = _main?.position ?? _lastKnownPosition;
    await _teardownSessions();
    _status = ClassroomPlaybackStatus.idle;
    _sources = const [];
    _mainSource = null;
    _secondarySource = null;
    _errorMessage = null;
    _refreshedOnce = false;
    _notify();
    await start(
      initialPosition: position > Duration.zero ? position : null,
      force: true,
    );
  }

  Future<void> _handlePlaybackError() async {
    if (_closed || _handlingError) return;
    _handlingError = true;
    try {
      final main = _main;
      final position = main?.position ?? _lastKnownPosition;
      final playing = (main?.isPlaying ?? false) && _foreground;
      final speed = _speed;
      final mainView = _mainSource?.viewNumber;
      final secondaryView = _secondarySource?.viewNumber;
      final dual = _secondary != null;
      if (_refreshedOnce) {
        _fail('回放资源已失效，请重试或打开网页版。');
        return;
      }
      _refreshedOnce = true;
      _playRequested = playing;
      await _teardownSessions();
      if (_closed) return;
      final loaded = await _loadSources();
      if (_closed) return;
      _sources = loaded;
      if (loaded.isEmpty) {
        _fail('暂无可播放视角，请打开网页版。');
        return;
      }
      final mainSource = loaded.firstWhere(
        (source) => source.viewNumber == mainView,
        orElse: () => _pickDefaultMain(loaded),
      );
      final replacement = await _createSession(
        mainSource,
        volume: _muted ? 0 : 1,
        speed: speed,
      );
      if (_closed) {
        await replacement.close();
        return;
      }
      _main = replacement;
      _mainSource = mainSource;
      _attachMain(replacement);
      if (position > Duration.zero) {
        await replacement.seekTo(_clamp(position, replacement.duration));
        if (_closed || _main != replacement) return;
      }
      if (!await _startMainIfAllowed(replacement, shouldPlay: playing)) return;
      if (dual) {
        final candidate = loaded.firstWhere(
          (source) =>
              source.viewNumber == secondaryView &&
              source.vodId != mainSource.vodId,
          orElse: () => preferredSecondarySource ?? mainSource,
        );
        if (candidate.vodId != mainSource.vodId) {
          final secondary = await _createSession(
            candidate,
            volume: 0,
            speed: _speed,
          );
          if (_closed || _main != replacement) {
            await secondary.close();
            return;
          }
          _secondary = secondary;
          _secondarySource = candidate;
          _attachSecondary(secondary);
          await _applyAudio();
          if (_closed || _main != replacement || _secondary != secondary) {
            return;
          }
          await secondary.seekTo(_clamp(position, secondary.duration));
          if (_closed || _main != replacement || _secondary != secondary) {
            return;
          }
          if (playing &&
              _foreground &&
              _playRequested &&
              replacement.isPlaying &&
              !secondary.isEnded) {
            await secondary.play();
            if (_closed ||
                _main != replacement ||
                _secondary != secondary ||
                !_foreground ||
                !_playRequested) {
              await secondary.pause();
              return;
            }
          }
        }
      }
      if (_closed || _main != replacement) return;
      _status = ClassroomPlaybackStatus.ready;
      _errorMessage = null;
      _lastMainPlaying = replacement.isPlaying;
      _lastObservedMainPosition = replacement.position;
      _notify();
    } catch (error, stackTrace) {
      if (_closed) return;
      AppLogger.error(error, stackTrace: stackTrace, context: '课堂回放错误恢复失败');
      _fail(
        error is ClassroomPlaybackSchoolPageRequired
            ? error.message
            : '回放资源已失效，请重试或打开网页版。',
      );
    } finally {
      _handlingError = false;
    }
  }

  Future<void> _saveProgress({bool force = false, bool ended = false}) async {
    final main = _main;
    if (main == null) return;
    final now = _now();
    final last = _lastProgressSaveAt;
    if (!force &&
        last != null &&
        now.difference(last) < _progressSaveInterval) {
      return;
    }
    _lastProgressSaveAt = now;
    final position = main.position;
    _lastKnownPosition = position;
    if (position <= Duration.zero) return;
    try {
      final duration = main.duration;
      if (ended ||
          (duration > Duration.zero &&
              position >= duration - const Duration(seconds: 2))) {
        await store.clear(lessonId);
      } else {
        await store.save(lessonId, position);
      }
    } catch (error, stackTrace) {
      // Progress is best effort and never blocks playback.
      AppLogger.error(error, stackTrace: stackTrace, context: '保存课堂回放进度失败');
    }
  }

  Future<void> _teardownSessions() async {
    ++_viewGeneration;
    final main = _main;
    final secondary = _secondary;
    _main = null;
    _secondary = null;
    _secondaryAudio = false;
    _secondaryPausedForMainBuffer = false;
    _ticker?.cancel();
    _ticker = null;
    if (main != null) {
      _detachMain(main);
      await main.close();
    }
    if (secondary != null) {
      _detachSecondary(secondary);
      await secondary.close();
    }
    await _wakelock.disable();
  }

  void _fail(String message) {
    _status = ClassroomPlaybackStatus.error;
    _errorMessage = message;
    _ticker?.cancel();
    _ticker = null;
    unawaited(_teardownSessions());
    _notify();
  }

  void _showMessage(String message) {
    // The panel renders coordinator state; transient messages are surfaced by
    // the caller through its own snack bar when needed.
    _errorMessage = message;
    _notify();
  }

  void _notify() {
    if (_closed) return;
    _notifiedPlaying = _main?.isPlaying;
    _notifiedDual = _secondary != null;
    _notifiedEnded = _main?.isEnded;
    _notifiedSecondaryEnded = _secondary?.isEnded;
    notifyListeners();
  }

  void _notifyIfChanged() {
    if (_closed) return;
    final playing = _main?.isPlaying;
    final dual = _secondary != null;
    final ended = _main?.isEnded;
    final secondaryEnded = _secondary?.isEnded;
    if (playing == _notifiedPlaying &&
        dual == _notifiedDual &&
        ended == _notifiedEnded &&
        secondaryEnded == _notifiedSecondaryEnded) {
      return;
    }
    _notifiedPlaying = playing;
    _notifiedDual = dual;
    _notifiedEnded = ended;
    _notifiedSecondaryEnded = secondaryEnded;
    notifyListeners();
  }

  @visibleForTesting
  void debugTick() => _tick();

  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    _ticker?.cancel();
    _ticker = null;
    await _saveProgress(force: true);
    await _teardownSessions();
    super.dispose();
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _ticker?.cancel();
    _ticker = null;
    final main = _main;
    final secondary = _secondary;
    _main = null;
    _secondary = null;
    if (main != null) {
      _detachMain(main);
      unawaited(main.close());
    }
    if (secondary != null) {
      _detachSecondary(secondary);
      unawaited(secondary.close());
    }
    unawaited(_wakelock.disable());
    super.dispose();
  }
}
