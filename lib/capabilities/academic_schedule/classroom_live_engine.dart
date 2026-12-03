import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../../services/logging/logger.dart';
import '../../services/reliability_event.dart';
import '../../services/usage_analytics_service.dart';
import 'classroom_player_shared.dart';
import 'classroom_recording_repository.dart';

typedef ClassroomLiveSourceLoader =
    Future<List<ClassroomLiveSource>> Function();
typedef ClassroomLiveLinkLoader = Future<List<ClassroomLiveLink>> Function();
typedef ClassroomLiveSessionFactory =
    Future<ClassroomLiveSession> Function(ClassroomLiveSource source);

enum ClassroomLiveStatus { idle, loading, ready, error }

/// One live HLS or FLV stream. Live has no seek or duration contract; the panel
/// only exposes play/pause, audio routing, link/view switching and fullscreen.
abstract class ClassroomLiveSession extends ChangeNotifier {
  bool get isPlaying;
  bool get isBuffering;
  bool get hasError;

  Future<void> initialize();
  Future<void> play();
  Future<void> pause();
  Future<void> setVolume(double volume);
  Widget buildView(BuildContext context);
  Future<void> close();
}

class VideoClassroomLiveSession extends ClassroomLiveSession {
  VideoClassroomLiveSession(this.source);

  final ClassroomLiveSource source;

  VideoPlayerController? _video;
  bool _closed = false;
  bool? _lastPlaying;
  bool? _lastBuffering;
  bool? _lastError;

  @override
  bool get isPlaying => _video?.value.isPlaying ?? false;

  @override
  bool get isBuffering => _video?.value.isBuffering ?? false;

  @override
  bool get hasError => _video?.value.hasError ?? false;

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
      await video.initialize().timeout(const Duration(seconds: 15));
      await video.setVolume(0);
      _syncState(force: true);
    } catch (_) {
      _syncState(force: true);
      rethrow;
    }
  }

  void _onVideoChanged() {
    if (_closed) return;
    _syncState();
  }

  void _syncState({bool force = false}) {
    if (_closed) return;
    final playing = isPlaying;
    final buffering = isBuffering;
    final error = hasError;
    if (!force &&
        playing == _lastPlaying &&
        buffering == _lastBuffering &&
        error == _lastError) {
      return;
    }
    _lastPlaying = playing;
    _lastBuffering = buffering;
    _lastError = error;
    notifyListeners();
  }

  @override
  Future<void> play() async => _video?.play();

  @override
  Future<void> pause() async => _video?.pause();

  @override
  Future<void> setVolume(double volume) async =>
      _video?.setVolume(volume.clamp(0.0, 1.0));

  @override
  Widget buildView(BuildContext context) {
    final video = _video;
    if (video == null) {
      return const ColoredBox(color: Colors.black);
    }
    return ColoredBox(color: Colors.black, child: VideoPlayer(video));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final video = _video;
    _video = null;
    video?.removeListener(_onVideoChanged);
    try {
      await video?.dispose();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '释放课堂直播播放器失败');
    }
    super.dispose();
  }
}

Future<ClassroomLiveSession> _defaultLiveSessionFactory(
  ClassroomLiveSource source,
) async {
  final session = VideoClassroomLiveSession(source);
  try {
    await session.initialize();
    return session;
  } catch (_) {
    await session.close();
    rethrow;
  }
}

/// Coordinates live HLS/FLV pictures without local progress or seeking.
/// Only the selected picture owns audio; secondary failures never stop the main.
class ClassroomLiveCoordinator extends ChangeNotifier {
  ClassroomLiveCoordinator({
    required ClassroomLiveSourceLoader loadSources,
    Future<List<ClassroomLiveSource>> Function(ClassroomLiveLink)?
    loadLinkSources,
    ClassroomLiveLinkLoader? loadLinks,
    ClassroomLiveSessionFactory? sessionFactory,
    ClassroomWakelock? wakelock,
  }) : _sourceLoader = loadSources,
       _linkSourceLoader = loadLinkSources,
       _linkLoader = loadLinks,
       _sessionFactory = sessionFactory ?? _defaultLiveSessionFactory,
       _wakelock = wakelock ?? const WakelockPlusClassroomWakelock();

  final ClassroomLiveSourceLoader _sourceLoader;
  final Future<List<ClassroomLiveSource>> Function(ClassroomLiveLink)?
  _linkSourceLoader;
  final ClassroomLiveLinkLoader? _linkLoader;
  ClassroomLiveLink _link = ClassroomLiveLink.hls;
  List<ClassroomLiveLink> _links = ClassroomLiveLink.values;
  bool _switchingLink = false;
  bool _secondaryAudio = false;
  ClassroomLiveLink get link => _link;
  List<ClassroomLiveLink> get links => _links;
  bool get switchingLink => _switchingLink;
  bool get canSwitchLink => _links.length > 1 && _linkSourceLoader != null;
  bool get secondaryAudio => _secondaryAudio;
  Future<List<ClassroomLiveSource>> _loadSources() =>
      _linkSourceLoader?.call(_link) ?? _sourceLoader();

  Future<void> selectAudio(bool secondary) async {
    _secondaryAudio = secondary && _secondary != null;
    await _applyAudio();
    _notify();
  }

  Future<void> _applyAudio() async {
    // Mute both before enabling the selected picture to avoid overlapping audio.
    await _session?.setVolume(0);
    await _secondary?.setVolume(0);
    if (!_muted) {
      await (_secondaryAudio ? _secondary : _session)?.setVolume(1);
    }
  }

  Future<void> setLink(ClassroomLiveLink link) async {
    if (_closed ||
        _switchingLink ||
        _switchingView ||
        _openingSecondary ||
        link == _link ||
        !_links.contains(link) ||
        _linkSourceLoader == null ||
        _session == null) {
      return;
    }
    final current = _session!;
    final oldSecondary = _secondary;
    final generation = ++_viewGeneration;
    final secondaryGeneration = ++_secondaryGeneration;
    _switchingLink = true;
    _errorMessage = null;
    _notify();
    ClassroomLiveSession? replacement;
    ClassroomLiveSession? secondary;
    var committed = false;
    try {
      final sources = await _linkSourceLoader(link);
      if (_closed ||
          generation != _viewGeneration ||
          secondaryGeneration != _secondaryGeneration) {
        return;
      }
      final source = sources.firstWhere(
        (s) => s.viewNumber == _source?.viewNumber,
      );
      replacement = await _createSession(source);
      if (_closed ||
          generation != _viewGeneration ||
          secondaryGeneration != _secondaryGeneration) {
        return;
      }
      ClassroomLiveSource? secondarySource;
      if (oldSecondary != null) {
        secondarySource = sources.firstWhere(
          (s) => s.viewNumber == _secondarySource?.viewNumber,
        );
        secondary = await _createSession(secondarySource);
      }
      if (_closed ||
          generation != _viewGeneration ||
          secondaryGeneration != _secondaryGeneration ||
          _session != current) {
        return;
      }
      await current.setVolume(0);
      await oldSecondary?.setVolume(0);
      if (_closed ||
          generation != _viewGeneration ||
          secondaryGeneration != _secondaryGeneration) {
        if (!_closed) await _applyAudio();
        return;
      }
      _detach(current);
      oldSecondary?.removeListener(_onSecondaryChanged);
      _session = replacement;
      _source = source;
      _secondary = secondary;
      _secondarySource = secondarySource;
      _sources = sources;
      _link = link;
      _attach(replacement);
      secondary?.addListener(_onSecondaryChanged);
      replacement = null;
      secondary = null;
      committed = true;
      await _applyAudio();
      await _applyPlayback(_session!);
      await _applySecondaryPlayback();
      _notify();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '切换课堂直播线路失败');
      if (!_closed) _showMessage('这条线路暂时不可用，请重试');
    } finally {
      if (committed) {
        await current.close();
        await oldSecondary?.close();
      }
      await replacement?.close();
      await secondary?.close();
      _switchingLink = false;
      _notify();
    }
  }

  final ClassroomLiveSessionFactory _sessionFactory;
  final ClassroomWakelock _wakelock;

  ClassroomLiveStatus _status = ClassroomLiveStatus.idle;
  List<ClassroomLiveSource> _sources = const [];
  ClassroomLiveSource? _source;
  ClassroomLiveSession? _session;
  ClassroomLiveSession? _secondary;
  ClassroomLiveSource? _secondarySource;
  int _secondaryGeneration = 0;
  bool _openingSecondary = false;
  bool _switchingView = false;
  String? _errorMessage;
  bool _refreshedOnce = false;
  bool _closed = false;
  bool _handlingError = false;
  bool _muted = false;
  bool _foreground = true;
  bool _playRequested = false;
  int _viewGeneration = 0;
  bool? _notifiedPlaying;
  bool? _notifiedBuffering;

  ClassroomLiveStatus get status => _status;
  List<ClassroomLiveSource> get sources => _sources;
  ClassroomLiveSource? get source => _source;
  ClassroomLiveSession? get session => _session;
  ClassroomLiveSession? get secondarySession => _secondary;
  ClassroomLiveSource? get secondarySource => _secondarySource;
  bool get dualEnabled => _secondary != null;
  bool get openingSecondary => _openingSecondary;
  bool get switchingView => _switchingView;
  List<ClassroomLiveSource> get secondaryCandidates =>
      _sources
          .where((candidate) => candidate.viewNumber != _source?.viewNumber)
          .toList();
  String? get errorMessage => _errorMessage;
  bool get isPlaying => _session?.isPlaying ?? false;
  bool get isBuffering => _session?.isBuffering ?? false;
  bool get isMuted => _muted;
  bool get isLoading => _status == ClassroomLiveStatus.loading;

  Future<void> start({bool force = false}) async {
    if (_closed || _status == ClassroomLiveStatus.loading) return;
    if (_status == ClassroomLiveStatus.ready && !force) return;
    final operation = UsageAnalyticsService.beginOperation(
      UserOperationId.courseRecordLive,
    );
    _playRequested = true;
    if (force) {
      await _closeSession();
      _sources = const [];
      _source = null;
    }
    _status = ClassroomLiveStatus.loading;
    _errorMessage = null;
    _refreshedOnce = false;
    _notify();
    await _resolveLinks();
    try {
      await _startInternal();
      if (_closed) {
        operation.cancel();
      } else {
        operation.succeed();
      }
    } catch (error, stackTrace) {
      if (!_refreshedOnce) {
        _refreshedOnce = true;
        try {
          await _startInternal();
          if (_closed) {
            operation.cancel();
          } else {
            operation.succeed();
          }
          return;
        } catch (retryError, retryStack) {
          AppLogger.error(
            retryError,
            stackTrace: retryStack,
            context: '准备课堂直播失败',
          );
          operation.fail(retryError);
          _fail(_messageFor(retryError));
          return;
        }
      }
      AppLogger.error(error, stackTrace: stackTrace, context: '准备课堂直播失败');
      operation.fail(error);
      _fail(_messageFor(error));
    }
  }

  String _messageFor(Object error) {
    if (error is ClassroomLiveUnavailable) return error.message;
    if (error is ClassroomRecordingException) return error.message;
    return '暂时无法准备直播，请稍后重试。';
  }

  /// The platform decides which protocols are exposed. A failed lookup keeps
  /// the previously known links so a working stream never becomes unreachable.
  Future<void> _resolveLinks() async {
    final loader = _linkLoader;
    if (loader != null) {
      try {
        final links = await loader();
        if (_closed) return;
        if (links.isNotEmpty) _links = links;
      } catch (error, stackTrace) {
        // Keep the current candidate set.
        AppLogger.error(error, stackTrace: stackTrace, context: '读取课堂直播线路失败');
      }
    }
    if (!_links.contains(_link)) _link = _links.first;
  }

  Future<void> _startInternal() async {
    final sources = await _loadSources();
    if (_closed) return;
    _sources = sources;
    if (sources.isEmpty) {
      throw const ClassroomLiveUnavailable('暂无可播放直播画面');
    }
    final selected = _pickDefault(sources);
    final session = await _createSession(selected);
    if (_closed) {
      await session.close();
      return;
    }
    _source = selected;
    _session = session;
    _attach(session);
    await _applyAudio();
    await _applyPlayback(session);
    _status = ClassroomLiveStatus.ready;
    _lastNotified();
    _notify();
  }

  ClassroomLiveSource _pickDefault(List<ClassroomLiveSource> sources) =>
      pickDefaultClassroomSource(
        sources,
        viewNumber: (source) => source.viewNumber,
        isTeacher: (source) => source.isTeacher,
      );

  Future<ClassroomLiveSession> _createSession(
    ClassroomLiveSource source,
  ) async {
    final session = await _sessionFactory(source);
    try {
      await session.setVolume(0);
    } catch (_) {
      await session.close();
      rethrow;
    }
    return session;
  }

  Future<void> _applyPlayback(ClassroomLiveSession session) async {
    if (_closed || _session != session) return;
    if (_foreground && _playRequested) {
      await session.play();
      if (!_closed && _session == session && _foreground && _playRequested) {
        await _wakelock.enable();
      }
    }
    // A background/pause/dispose event can arrive while play or wakelock is pending.
    if (_closed || _session != session || !_foreground || !_playRequested) {
      await session.pause();
      await _wakelock.disable();
    }
    await _applySecondaryPlayback();
  }

  void _attach(ClassroomLiveSession session) {
    _lastNotified();
    session.addListener(_onSessionChanged);
  }

  void _detach(ClassroomLiveSession session) {
    session.removeListener(_onSessionChanged);
  }

  void _onSessionChanged() {
    if (_closed) return;
    final session = _session;
    if (session == null) return;
    if (session.hasError) {
      unawaited(Future<void>.microtask(_handleError));
      return;
    }
    if (!session.isPlaying &&
        _notifiedPlaying == true &&
        !session.isBuffering) {
      _playRequested = false;
      unawaited(_wakelock.disable());
    }
    _notifyIfChanged();
    unawaited(_applySecondaryPlayback());
  }

  Future<void> togglePlay() async {
    final session = _session;
    if (session == null) {
      await start();
      return;
    }
    _playRequested = !session.isPlaying;
    await _applyPlayback(session);
    _notify();
  }

  Future<void> toggleMute() async {
    _muted = !_muted;
    await _applyAudio();
    _notify();
  }

  Future<void> setView(ClassroomLiveSource source) async {
    if (_closed || _switchingLink) return;
    if (_source?.viewNumber == source.viewNumber) {
      ++_viewGeneration;
      _switchingView = false;
      _notify();
      return;
    }
    if (_secondarySource?.viewNumber == source.viewNumber) {
      await swapViews();
      return;
    }
    final current = _session;
    if (current == null) {
      await start();
      return;
    }
    final generation = ++_viewGeneration;
    _switchingView = true;
    _errorMessage = null;
    _notify();
    ClassroomLiveSession replacement;
    try {
      source = await _freshSource(source.viewNumber);
      replacement = await _createSession(source);
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '切换课堂直播主画面失败');
      if (!_closed && generation == _viewGeneration) {
        _switchingView = false;
        _showMessage('这个画面暂时无法播放，请重试');
      }
      return;
    }
    if (_closed || generation != _viewGeneration || _session != current) {
      await replacement.close();
      return;
    }
    await current.setVolume(0);
    _detach(current);
    _session = replacement;
    _source = source;
    _attach(replacement);
    await _applyAudio();
    await _applyPlayback(replacement);
    _switchingView = false;
    _errorMessage = null;
    _lastNotified();
    _notify();
    await current.close();
  }

  // The school allocates short-lived live stream URLs. Resolve a new address
  // when opening a picture rather than reusing an idle URL from initial load.
  Future<ClassroomLiveSource> _freshSource(int viewNumber) async {
    final sources = await _loadSources();
    if (_closed) throw StateError('closed');
    final source =
        sources.where((source) => source.viewNumber == viewNumber).firstOrNull;
    if (source == null) throw const ClassroomLiveUnavailable('这个画面暂时不可用');
    _sources = sources;
    return source;
  }

  Future<void> toggleDual() async {
    if (_secondary != null || _openingSecondary) {
      await closeSecondary();
      return;
    }
    final candidates = secondaryCandidates;
    if (candidates.isEmpty) return;
    await setSecondaryView(
      candidates.where((source) => source.isPpt).firstOrNull ??
          candidates.first,
    );
  }

  Future<void> setSecondaryView(ClassroomLiveSource source) async {
    if (_closed ||
        _switchingLink ||
        _session == null ||
        source.viewNumber == _source?.viewNumber) {
      return;
    }
    if (_secondarySource?.viewNumber == source.viewNumber) {
      ++_secondaryGeneration;
      _openingSecondary = false;
      _notify();
      return;
    }
    final generation = ++_secondaryGeneration;
    _openingSecondary = true;
    _errorMessage = null;
    _notify();
    ClassroomLiveSession replacement;
    try {
      source = await _freshSource(source.viewNumber);
      replacement = await _createSession(source);
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '开启课堂直播副画面失败');
      if (!_closed && generation == _secondaryGeneration) {
        _openingSecondary = false;
        _showMessage('副画面暂时无法播放，请重试');
      }
      return;
    }
    if (_closed ||
        generation != _secondaryGeneration ||
        source.viewNumber == _source?.viewNumber) {
      if (!_closed && generation == _secondaryGeneration) {
        _openingSecondary = false;
        _notify();
      }
      await replacement.close();
      return;
    }
    final old = _secondary;
    await old?.setVolume(0);
    old?.removeListener(_onSecondaryChanged);
    _secondary = replacement;
    _secondarySource = source;
    _openingSecondary = false;
    replacement.addListener(_onSecondaryChanged);
    await _applyAudio();
    await _applySecondaryPlayback();
    _notify();
    await old?.close();
  }

  Future<void> _applySecondaryPlayback() async {
    final secondary = _secondary;
    if (secondary == null || secondary.hasError) return;
    final shouldPlay =
        !_closed && _foreground && _playRequested && isPlaying && !isBuffering;
    if (shouldPlay && !secondary.isPlaying) await secondary.play();
    // Recheck after the asynchronous play call: background/close can win it.
    if (_closed ||
        _secondary != secondary ||
        !_foreground ||
        !_playRequested ||
        !isPlaying ||
        isBuffering) {
      await secondary.pause();
    }
  }

  void _onSecondaryChanged() {
    final failed = _secondary;
    if (_closed || failed?.hasError != true) return;
    unawaited(
      Future<void>.microtask(() async {
        if (_closed || _secondary != failed) return;
        await closeSecondary();
        _showMessage('副画面连接中断，可重新开启');
      }),
    );
  }

  Future<void> closeSecondary() async {
    ++_secondaryGeneration;
    _openingSecondary = false;
    final secondary = _secondary;
    _secondary = null;
    _secondarySource = null;
    _secondaryAudio = false;
    await _applyAudio();
    secondary?.removeListener(_onSecondaryChanged);
    _notify();
    await secondary?.close();
  }

  Future<void> swapViews() async {
    final main = _session;
    final secondary = _secondary;
    final secondarySource = _secondarySource;
    if (_closed ||
        _switchingLink ||
        main == null ||
        secondary == null ||
        secondarySource == null) {
      return;
    }
    ++_viewGeneration;
    ++_secondaryGeneration;
    _switchingView = false;
    _openingSecondary = false;
    _detach(main);
    secondary.removeListener(_onSecondaryChanged);
    _secondary = main;
    _secondarySource = _source;
    _session = secondary;
    _source = secondarySource;
    _attach(secondary);
    main.addListener(_onSecondaryChanged);
    await _applyAudio();
    await _applyPlayback(secondary);
    _notify();
  }

  Future<void> handleAppBackground() async {
    _foreground = false;
    _playRequested = false;
    await _session?.pause();
    await _secondary?.pause();
    await _wakelock.disable();
    _notifyIfChanged();
  }

  void handleAppForeground() {
    _foreground = true;
    // Returning to the foreground never resumes a live stream automatically.
  }

  Future<void> retry() async {
    if (_closed) return;
    await _closeSession();
    _status = ClassroomLiveStatus.idle;
    _sources = const [];
    _source = null;
    _errorMessage = null;
    _refreshedOnce = false;
    _notify();
    await start(force: true);
  }

  Future<void> _handleError() async {
    if (_closed || _handlingError) return;
    _handlingError = true;
    try {
      final viewNumber = _source?.viewNumber;
      if (_refreshedOnce) {
        _fail('直播信号已失效');
        return;
      }
      _refreshedOnce = true;
      await _closeSession();
      final sources = await _loadSources();
      if (_closed) return;
      _sources = sources;
      if (sources.isEmpty) {
        _fail('暂无可播放直播画面');
        return;
      }
      final selected = sources.firstWhere(
        (source) => source.viewNumber == viewNumber,
        orElse: () => _pickDefault(sources),
      );
      final replacement = await _createSession(selected);
      if (_closed) {
        await replacement.close();
        return;
      }
      _source = selected;
      _session = replacement;
      _attach(replacement);
      await _applyAudio();
      await _applyPlayback(replacement);
      _status = ClassroomLiveStatus.ready;
      _errorMessage = null;
      _lastNotified();
      _notify();
    } catch (error, stackTrace) {
      AppLogger.error(error, stackTrace: stackTrace, context: '课堂直播错误恢复失败');
      _fail(_messageFor(error));
    } finally {
      _handlingError = false;
    }
  }

  void _fail(String message) {
    _status = ClassroomLiveStatus.error;
    _errorMessage = message;
    unawaited(_closeSession());
    unawaited(_wakelock.disable());
    _notify();
  }

  void _showMessage(String message) {
    _errorMessage = message;
    _notify();
  }

  Future<void> _closeSession() async {
    ++_viewGeneration;
    ++_secondaryGeneration;
    _switchingView = false;
    _openingSecondary = false;
    final secondary = _secondary;
    _secondary = null;
    _secondarySource = null;
    _secondaryAudio = false;
    secondary?.removeListener(_onSecondaryChanged);
    final session = _session;
    _session = null;
    if (session != null) _detach(session);
    await Future.wait([
      if (session != null) session.close(),
      if (secondary != null) secondary.close(),
      _wakelock.disable(),
    ]);
  }

  void _lastNotified() {
    _notifiedPlaying = _session?.isPlaying;
    _notifiedBuffering = _session?.isBuffering;
  }

  void _notify() {
    if (_closed) return;
    _lastNotified();
    notifyListeners();
  }

  void _notifyIfChanged() {
    if (_closed) return;
    final playing = _session?.isPlaying;
    final buffering = _session?.isBuffering;
    if (playing == _notifiedPlaying && buffering == _notifiedBuffering) {
      return;
    }
    _notifiedPlaying = playing;
    _notifiedBuffering = buffering;
    notifyListeners();
  }

  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    await _closeSession();
    super.dispose();
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    ++_viewGeneration;
    ++_secondaryGeneration;
    final secondary = _secondary;
    _secondary = null;
    secondary?.removeListener(_onSecondaryChanged);
    if (secondary != null) unawaited(secondary.close());
    final session = _session;
    _session = null;
    if (session != null) {
      _detach(session);
      unawaited(session.close());
    }
    unawaited(_wakelock.disable());
    super.dispose();
  }
}
