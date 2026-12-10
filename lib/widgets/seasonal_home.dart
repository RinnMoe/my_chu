import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:seasonal_decor/seasonal_decor.dart';

import '../capabilities/east8_time.dart';
import '../services/app_content/seasonal_decor_config.dart';
import '../services/app_content/seasonal_decor_feed.dart';
import '../services/temporal_change_service.dart';
import 'root_destination_active_scope.dart';

/// Owns the render and refresh lifetime of the visible homepage.
class SeasonalHome extends StatefulWidget {
  const SeasonalHome({
    super.key,
    required this.builder,
    this.feed,
    this.clock = DateTime.now,
  });

  final Widget Function(BuildContext context, String title) builder;
  final SeasonalDecorFeed? feed;
  final DateTime Function() clock;

  @override
  State<SeasonalHome> createState() => _SeasonalHomeState();
}

class _SeasonalHomeState extends State<SeasonalHome>
    with WidgetsBindingObserver {
  static const _refreshInterval = Duration(minutes: 5);
  late final SeasonalDecorFeed _feed = widget.feed ?? SeasonalDecorFeed.shared;
  List<SeasonalDecorCampaign> _campaigns = const [];
  SeasonalDecorCampaign? _playing;
  DateTime? _lastRefresh;
  Timer? _poll;
  Timer? _boundary;
  Timer? _playEnd;
  bool _visible = false;
  bool _routeVisible = false;
  bool _reduceMotion = false;
  int _requestGeneration = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _feed.permissions.addListener(_permissionsChanged);
    TemporalChangeService.revision.addListener(_timeChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeVisible =
        RootDestinationActiveScope.activeOf(context) &&
        (ModalRoute.of(context)?.isCurrent ?? true);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final motionChanged = reduceMotion != _reduceMotion;
    _reduceMotion = reduceMotion;
    final visibilityChanged = _updateVisibility(
      WidgetsBinding.instance.lifecycleState,
    );
    if (!_visible) return;
    if (visibilityChanged || motionChanged) _reconcile();
    if (visibilityChanged) {
      final generation = _requestGeneration;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _visible && generation == _requestGeneration) {
          _ensureFresh();
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_updateVisibility(state)) {
      setState(() {
        if (_visible) _reconcile();
      });
    }
    if (_visible && state == AppLifecycleState.resumed) {
      _ensureFresh(force: true);
    }
  }

  bool _updateVisibility(AppLifecycleState? state) {
    final visible =
        _routeVisible && (state == null || state == AppLifecycleState.resumed);
    if (visible == _visible) return false;

    _visible = visible;
    if (!visible) {
      _stopPlaying();
      _requestGeneration++;
      _poll?.cancel();
      _boundary?.cancel();
    } else if (_lastRefresh case final last?) {
      final age = widget.clock().difference(last);
      if (age.isNegative || age >= _refreshInterval) _campaigns = const [];
    }
    return true;
  }

  void _ensureFresh({bool force = false}) {
    final last = _lastRefresh;
    final elapsed =
        last == null ? _refreshInterval : widget.clock().difference(last);
    if (force || elapsed.isNegative || elapsed >= _refreshInterval) {
      unawaited(_refresh());
    } else {
      _scheduleRefresh(_refreshInterval - elapsed);
    }
  }

  void _scheduleRefresh(Duration delay) {
    _poll?.cancel();
    _poll = Timer(delay, _refresh);
  }

  Future<void> _refresh() async {
    final generation = ++_requestGeneration;
    final campaigns = await _feed.refresh();
    if (!mounted || !_visible || generation != _requestGeneration) return;
    _lastRefresh = widget.clock();
    setState(() {
      _campaigns = campaigns;
      _reconcile();
    });
    _scheduleRefresh(_refreshInterval);
  }

  void _permissionsChanged() {
    _requestGeneration++;
    _feed.invalidate();
    _lastRefresh = null;
    setState(() {
      _campaigns = const [];
      _stopPlaying();
    });
    if (_visible) _ensureFresh(force: true);
  }

  void _timeChanged() {
    if (!_visible) return;
    setState(_reconcile);
    _ensureFresh(force: true);
  }

  SeasonalDecorCampaign? _active(DateTime now) =>
      _campaigns.where((campaign) => campaign.isActiveAt(now)).firstOrNull;

  void _reconcile() {
    final now = widget.clock();
    final active = _active(now);
    final playing = _playing;
    final animation = active?.animation;
    if (playing != null &&
        (_reduceMotion ||
            playing.id != active?.id ||
            animation == null ||
            playing.animation!.config != animation.config ||
            playing.animation!.opacity != animation.opacity ||
            playing.animation!.duration != animation.duration)) {
      _stopPlaying();
    }
    if (animation != null &&
        !_reduceMotion &&
        _feed.claimPlayback(active!.id)) {
      _playing = active;
      final remaining = active.endsAt.difference(now);
      _playEnd = Timer(
        remaining < animation.duration ? remaining : animation.duration,
        () => setState(_stopPlaying),
      );
    }
    _boundary?.cancel();
    var next = _nextDayPart(now);
    for (final campaign in _campaigns) {
      for (final boundary in [campaign.startsAt, campaign.endsAt]) {
        if (boundary.isAfter(now) && boundary.isBefore(next)) next = boundary;
      }
    }
    _boundary = Timer(next.difference(now), () => setState(_reconcile));
  }

  void _stopPlaying() {
    _playEnd?.cancel();
    _playEnd = null;
    _playing = null;
  }

  static int _east8Hour(DateTime now) => now.toUtc().add(east8Offset).hour;

  static String _dayPart(DateTime now) {
    final hour = _east8Hour(now);
    if (hour >= 6 && hour < 12) return '早上好';
    if (hour >= 12 && hour < 14) return '中午好';
    if (hour >= 14 && hour < 18) return '下午好';
    return '晚上好';
  }

  static DateTime _nextDayPart(DateTime now) {
    final east8 = now.toUtc().add(east8Offset);
    final nextHour =
        [6, 12, 14, 18].where((hour) => hour > east8.hour).firstOrNull;
    return DateTime.utc(
      east8.year,
      east8.month,
      east8.day + (nextHour == null ? 1 : 0),
      nextHour ?? 6,
    ).subtract(east8Offset);
  }

  @override
  Widget build(BuildContext context) {
    final now = widget.clock();
    final active = _active(now);
    final title = active?.greeting ?? _dayPart(now);
    final playing = _playing;
    final animation = playing?.animation;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.builder(context, title),
        if (_visible &&
            !_reduceMotion &&
            animation != null &&
            playing?.id == active?.id)
          Positioned.fill(
            bottom: bottomInset,
            child: ClipRect(
              child: IgnorePointer(
                child: ExcludeSemantics(
                  child: SeasonalDecor(
                    key: ValueKey(playing!.id),
                    preset: animation.preset,
                    opacity: animation.opacity,
                    playDuration: animation.duration,
                    settleOnDisable: false,
                    adaptColorsToTheme: false,
                    showText: false,
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _feed.permissions.removeListener(_permissionsChanged);
    TemporalChangeService.revision.removeListener(_timeChanged);
    _poll?.cancel();
    _boundary?.cancel();
    _stopPlaying();
    super.dispose();
  }
}
