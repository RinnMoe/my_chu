import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/widgets.dart';

import '../config/decor_config.dart';
import '../config/intensity.dart';
import '../controller/seasonal_decor_controller.dart';
import '../engine/decor_controller.dart';
import '../engine/decor_painter.dart';
import '../engine/particle.dart';
import '../presets/celebration_preset.dart';
import '../presets/seasonal_preset.dart';
import '../utils/lifecycle_pause.dart';
import '../utils/reduce_motion.dart';

/// Adds seasonal decorative overlays to any widget.
class SeasonalDecor extends StatefulWidget {
  /// The widget below the overlay.
  final Widget child;

  /// The decorative seasonal preset to render.
  ///
  /// When omitted, the widget starts with no seasonal preset and can still
  /// display controller-triggered celebrations.
  final SeasonalPreset? preset;

  /// Optional public controller for one-shot action celebrations.
  final SeasonalDecorController? controller;

  /// Whether the overlay is visible.
  final bool enabled;

  /// Density and speed profile.
  final DecorIntensity intensity;

  /// Global overlay opacity.
  final double opacity;

  /// Whether to honor the platform reduce motion setting.
  final bool respectReduceMotion;

  /// Whether to pause animation when the app is inactive.
  final bool pauseWhenInactive;

  /// Whether to ignore pointer events on the overlay.
  final bool ignorePointer;

  /// How long the animation plays before stopping.
  final Duration playDuration;

  /// Whether to let particles settle after stopping.
  final bool settleOnDisable;

  /// Optional repeat cadence for the animation.
  final Duration? repeatEvery;

  /// Whether to render decorative backdrops.
  final bool showBackdrop;

  /// Whether to keep drawing backdrops when [enabled] is false.
  final bool showBackdropWhenDisabled;

  /// Whether to paint backdrops in the [BackdropLayer.background] layer.
  final bool showBackgroundBackdrops;

  /// Optional custom widget to replace built-in background backdrops.
  ///
  /// When provided, built-in [BackdropLayer.background] backdrops are hidden
  /// and this widget is painted behind particles/decorative backdrops.
  final Widget? backgroundBackdrop;

  /// Whether to paint backdrops in the [BackdropLayer.decorative] layer.
  final bool showDecorativeBackdrops;

  /// Raw greeting text visibility preference.
  ///
  /// - `true`: show greeting text (defaults to preset message if [text] empty)
  /// - `false`: hide greeting text entirely
  /// - `null`: show only when [text] is non-empty
  final bool? _showText;

  /// Resolved greeting visibility flag for compatibility.
  ///
  /// Returns `true` only when `showText: true` is passed explicitly.
  bool get showText => _showText == true;

  /// Optional custom greeting text.
  ///
  /// When null or empty, a preset-based default greeting is used only when
  /// `showText: true` is passed explicitly.
  final String? text;

  /// Optional style override for greeting text.
  final TextStyle? textStyle;

  /// Opacity multiplier for greeting text.
  ///
  /// Defaults to `0.5`.
  final double textOpacity;

  /// Alignment for greeting text overlay.
  final Alignment textAlignment;

  /// Padding around greeting text overlay.
  final EdgeInsets textPadding;

  /// How long the text stays visible before exiting.
  final Duration textDisplayDuration;

  /// Duration of the text enter/exit animation.
  final Duration textAnimationDuration;

  /// Slide offset used when the text is hidden.
  final Offset textSlideOffset;

  /// Additional speed multiplier for particle motion.
  ///
  /// `1.0` keeps preset speeds. Higher values make the animation faster.
  final double particleSpeedMultiplier;

  /// Additional size multiplier for particle visuals.
  ///
  /// `1.0` keeps preset sizes. Higher values make particles larger.
  final double particleSizeMultiplier;

  /// Additional density multiplier for decorative backdrops.
  ///
  /// Affects decorative backdrop details such as garland bulbs and bunting
  /// flags. `1.0` keeps preset density.
  final double decorativeBackdropDensityMultiplier;

  /// Optional fixed row count for decorative backdrop strings.
  ///
  /// Applies to decorative rows such as garlands, bunting, Ramadan lights,
  /// and Ramadan bunting. When null, each backdrop uses its own auto layout.
  final int? decorativeBackdropRows;

  /// Optional fixed row count for Ramadan bunting decorative backdrop.
  ///
  /// When null, row count is chosen automatically from density.
  final int? ramadanBuntingRows;

  /// Whether to adapt particle/backdrop colors to platform brightness.
  ///
  /// In light theme, colors are boosted for better visibility.
  final bool adaptColorsToTheme;

  /// Optional particle shape overrides applied to [preset] as
  /// `List<ParticleShape>`.
  final List<ParticleShape>? presetShapes;

  /// Optional full style overrides applied to [preset] as
  /// `List<ParticleStyle>`.
  final List<ParticleStyle>? presetStyles;

  /// Optional per-shape speed multipliers applied to [preset] as
  /// `Map<ParticleShape, double>`.
  final Map<ParticleShape, double>? presetShapeSpeedMultipliers;

  /// Optional single backdrop override applied to [preset].
  final DecorBackdrop? presetBackdrop;

  /// Optional backdrop list override applied to [preset] as
  /// `List<DecorBackdrop>`.
  final List<DecorBackdrop>? presetBackdrops;

  /// Optional backdrop type override applied to [preset].
  final BackdropType? presetBackdropType;

  /// Optional backdrop anchor override applied to [preset].
  final Offset? presetBackdropAnchor;

  /// Optional backdrop size override applied to [preset].
  final double? presetBackdropSizeFactor;

  /// Optional backdrop color override applied to [preset].
  final Color? presetBackdropColor;

  /// Optional backdrop opacity override applied to [preset].
  final double? presetBackdropOpacity;

  /// Optional fireworks toggle override applied to [preset].
  final bool? presetEnableFireworks;

  const SeasonalDecor({
    super.key,
    required this.child,
    this.preset,
    this.controller,
    this.enabled = true,
    this.intensity = DecorIntensity.medium,
    this.opacity = 1.0,
    this.respectReduceMotion = true,
    this.pauseWhenInactive = true,
    this.ignorePointer = true,
    this.playDuration = const Duration(seconds: 5),
    this.settleOnDisable = true,
    this.repeatEvery,
    this.showBackdrop = true,
    this.showBackdropWhenDisabled = true,
    this.showBackgroundBackdrops = true,
    this.backgroundBackdrop,
    this.showDecorativeBackdrops = true,
    bool? showText,
    this.text,
    this.textStyle,
    this.textOpacity = 0.5,
    this.textAlignment = Alignment.topCenter,
    this.textPadding = const EdgeInsets.fromLTRB(20, 56, 20, 0),
    this.textDisplayDuration = const Duration(milliseconds: 1800),
    this.textAnimationDuration = const Duration(milliseconds: 550),
    this.textSlideOffset = const Offset(0, -0.2),
    this.particleSpeedMultiplier = 1.0,
    this.particleSizeMultiplier = 1.0,
    this.decorativeBackdropDensityMultiplier = 1.0,
    this.decorativeBackdropRows,
    this.ramadanBuntingRows,
    this.adaptColorsToTheme = true,
    this.presetShapes,
    this.presetStyles,
    this.presetShapeSpeedMultipliers,
    this.presetBackdrop,
    this.presetBackdrops,
    this.presetBackdropType,
    this.presetBackdropAnchor,
    this.presetBackdropSizeFactor,
    this.presetBackdropColor,
    this.presetBackdropOpacity,
    this.presetEnableFireworks,
  }) : _showText = showText;

  @override
  State<SeasonalDecor> createState() => _SeasonalDecorState();
}

class _SeasonalDecorState extends State<SeasonalDecor>
    with TickerProviderStateMixin {
  static final SeasonalPreset _nonePreset = SeasonalPreset.none();
  static final RegExp _arabicTextRegExp = RegExp(
    r'[\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF\uFB50-\uFDFF\uFE70-\uFEFF]',
  );

  late DecorController _controller;
  late LifecyclePause _lifecyclePause;
  Size _lastSize = Size.zero;
  bool _appPaused = false;
  bool _reduceMotion = false;
  bool _playing = true;
  bool _textVisible = false;
  bool _textShownInCurrentSeries = false;
  bool _didRunFirstTextCycle = false;
  Brightness _themeBrightness =
      WidgetsBinding.instance.platformDispatcher.platformBrightness;
  Timer? _stopTimer;
  Timer? _repeatTimer;
  Timer? _textHideTimer;
  DateTime? _textHideDeadline;
  Duration? _textHideRemaining;
  int _textCycleToken = 0;
  SeasonalDecorController? _boundController;
  int _lastCelebrationToken = 0;
  CelebrationPreset? _activeCelebration;
  bool _celebrationSettling = false;

  SeasonalPreset get _basePreset => widget.preset ?? _nonePreset;
  bool get _isCelebrationActive => _activeCelebration != null;
  bool get _effectiveEnabled => widget.enabled || _isCelebrationActive;
  bool get _isEffectivelyNone => _basePreset.isNone && !_isCelebrationActive;

  @override
  void initState() {
    super.initState();
    _bindController(widget.controller);
    _controller = DecorController(
      vsync: this,
      config: _resolveConfig(),
    );
    _controller.addListener(_handleControllerTick);
    _lifecyclePause = LifecyclePause(
      onPaused: _handlePaused,
      onResumed: _handleResumed,
      enabled: widget.pauseWhenInactive,
    );
    if (widget.enabled && !_basePreset.isNone) {
      _startPlayCycle();
    } else {
      _playing = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = MediaQuery.platformBrightnessOf(context);
    if (brightness != _themeBrightness) {
      _themeBrightness = brightness;
      if (widget.adaptColorsToTheme) {
        _controller.updateConfig(_resolveConfig());
        _applySystemControls();
      }
    }
    _updateReduceMotion();
    _syncAnimation();
  }

  void _bindController(SeasonalDecorController? controller) {
    if (identical(_boundController, controller)) {
      return;
    }
    _boundController?.removeListener(_handleCelebrationRequested);
    _boundController = controller;
    _lastCelebrationToken = controller?.celebrationToken ?? 0;
    _boundController?.addListener(_handleCelebrationRequested);
  }

  void _handleCelebrationRequested() {
    final controller = _boundController;
    if (controller == null) {
      return;
    }
    if (_lastCelebrationToken == controller.celebrationToken) {
      return;
    }
    _lastCelebrationToken = controller.celebrationToken;
    final preset = controller.latestCelebration;
    if (preset == null) {
      return;
    }
    _startCelebration(preset);
  }

  @override
  void didUpdateWidget(covariant SeasonalDecor oldWidget) {
    super.didUpdateWidget(oldWidget);
    _bindController(widget.controller);

    final oldBasePreset = oldWidget.preset ?? _nonePreset;

    if (oldBasePreset != _basePreset ||
        oldWidget.intensity != widget.intensity ||
        oldWidget.showBackgroundBackdrops != widget.showBackgroundBackdrops ||
        oldWidget.backgroundBackdrop != widget.backgroundBackdrop ||
        oldWidget.showDecorativeBackdrops != widget.showDecorativeBackdrops ||
        oldWidget.particleSpeedMultiplier != widget.particleSpeedMultiplier ||
        oldWidget.particleSizeMultiplier != widget.particleSizeMultiplier ||
        oldWidget.adaptColorsToTheme != widget.adaptColorsToTheme ||
        _presetOverridesChanged(oldWidget)) {
      _controller.updateConfig(_resolveConfig());
      _applySystemControls();
      _syncAnimation();
    }
    if (_isEffectivelyNone) {
      _cancelTimers();
      _hideText();
      _resetTextSeries();
      _playing = false;
      _syncAnimation();
      return;
    }
    if (oldWidget.pauseWhenInactive != widget.pauseWhenInactive) {
      _lifecyclePause.setEnabled(widget.pauseWhenInactive);
      if (!widget.pauseWhenInactive) {
        _appPaused = false;
        _syncAnimation();
      }
    }
    if (oldWidget.respectReduceMotion != widget.respectReduceMotion) {
      _updateReduceMotion();
      _syncAnimation();
    }
    if (oldWidget.enabled != widget.enabled) {
      if (widget.enabled) {
        if (!_basePreset.isNone) {
          _startPlayCycle();
        }
      } else {
        _cancelTimers();
        _hideText();
        _resetTextSeries();
        _playing = false;
        _applySystemControls();
        _syncAnimation();
      }
      return;
    }
    final textSettingsChanged = oldWidget._showText != widget._showText ||
        oldWidget.text != widget.text ||
        oldWidget.textStyle != widget.textStyle ||
        oldWidget.textOpacity != widget.textOpacity ||
        oldWidget.textAlignment != widget.textAlignment ||
        oldWidget.textPadding != widget.textPadding ||
        oldWidget.textDisplayDuration != widget.textDisplayDuration ||
        oldWidget.textAnimationDuration != widget.textAnimationDuration ||
        oldWidget.textSlideOffset != widget.textSlideOffset;
    if (textSettingsChanged || oldBasePreset != _basePreset) {
      _resetTextSeries();
      if (_effectiveEnabled) {
        _startTextCycle(force: true);
      } else {
        _hideText();
      }
    }
    if (oldWidget.playDuration != widget.playDuration ||
        oldWidget.repeatEvery != widget.repeatEvery) {
      if (widget.enabled && !_basePreset.isNone && !_isCelebrationActive) {
        _startPlayCycle();
      } else {
        _cancelTimers();
      }
    }
    if (oldWidget.settleOnDisable != widget.settleOnDisable) {
      _applySystemControls();
      _syncAnimation();
    }
  }

  void _handlePaused() {
    if (_appPaused) {
      return;
    }
    _appPaused = true;
    _pausePendingTextHideIfAny();
    _syncAnimation();
  }

  void _handleResumed() {
    if (!_appPaused) {
      return;
    }
    _appPaused = false;
    _resumePendingTextHideIfAny();
    _syncAnimation();
  }

  void _updateReduceMotion() {
    final shouldReduce =
        widget.respectReduceMotion && ReduceMotion.isEnabled(context);
    _reduceMotion = shouldReduce;
  }

  DecorConfig _resolveConfig() {
    final baseConfig = _activeCelebration != null
        ? _activeCelebration!.resolve()
        : _resolvePreset().resolve(widget.intensity);
    final speedAdjusted = _applySpeedMultiplier(baseConfig);
    final sizeAdjusted = _applySizeMultiplier(speedAdjusted);
    final themed = widget.adaptColorsToTheme
        ? _adaptColorsForTheme(sizeAdjusted)
        : sizeAdjusted;
    return _applyBackdropLayerVisibility(themed);
  }

  DecorConfig _applyBackdropLayerVisibility(DecorConfig config) {
    final effectiveShowBackgroundBackdrops =
        widget.showBackgroundBackdrops && widget.backgroundBackdrop == null;

    if (effectiveShowBackgroundBackdrops && widget.showDecorativeBackdrops) {
      return config;
    }

    bool shouldKeep(DecorBackdrop backdrop) {
      switch (backdrop.layer) {
        case BackdropLayer.background:
          return effectiveShowBackgroundBackdrops;
        case BackdropLayer.decorative:
          return widget.showDecorativeBackdrops;
      }
    }

    final filteredBackdrops = [
      for (final backdrop in config.backdrops)
        if (shouldKeep(backdrop)) backdrop,
    ];

    final singleBackdrop = config.backdrop;
    final filteredBackdrop =
        singleBackdrop != null && shouldKeep(singleBackdrop)
            ? singleBackdrop
            : null;

    return config.copyWith(
      backdrop: filteredBackdrop,
      backdrops: filteredBackdrops,
    );
  }

  SeasonalPreset _resolvePreset() {
    final hasOverrides = widget.presetShapes != null ||
        widget.presetStyles != null ||
        (widget.presetShapeSpeedMultipliers?.isNotEmpty ?? false) ||
        widget.presetBackdrop != null ||
        widget.presetBackdrops != null ||
        widget.presetBackdropType != null ||
        widget.presetBackdropAnchor != null ||
        widget.presetBackdropSizeFactor != null ||
        widget.presetBackdropColor != null ||
        widget.presetBackdropOpacity != null ||
        widget.presetEnableFireworks != null;

    if (!hasOverrides) {
      return _basePreset;
    }

    return _basePreset.withOverrides(
      shapes: widget.presetShapes,
      styles: widget.presetStyles,
      shapeSpeedMultipliers: widget.presetShapeSpeedMultipliers,
      backdrop: widget.presetBackdrop,
      backdrops: widget.presetBackdrops,
      backdropType: widget.presetBackdropType,
      backdropAnchor: widget.presetBackdropAnchor,
      backdropSizeFactor: widget.presetBackdropSizeFactor,
      backdropColor: widget.presetBackdropColor,
      backdropOpacity: widget.presetBackdropOpacity,
      enableFireworks: widget.presetEnableFireworks,
    );
  }

  bool _presetOverridesChanged(SeasonalDecor oldWidget) {
    return !listEquals(oldWidget.presetShapes, widget.presetShapes) ||
        !listEquals(oldWidget.presetStyles, widget.presetStyles) ||
        !mapEquals(
          oldWidget.presetShapeSpeedMultipliers,
          widget.presetShapeSpeedMultipliers,
        ) ||
        oldWidget.presetBackdrop != widget.presetBackdrop ||
        !listEquals(oldWidget.presetBackdrops, widget.presetBackdrops) ||
        oldWidget.presetBackdropType != widget.presetBackdropType ||
        oldWidget.presetBackdropAnchor != widget.presetBackdropAnchor ||
        oldWidget.presetBackdropSizeFactor != widget.presetBackdropSizeFactor ||
        oldWidget.presetBackdropColor != widget.presetBackdropColor ||
        oldWidget.presetBackdropOpacity != widget.presetBackdropOpacity ||
        oldWidget.presetEnableFireworks != widget.presetEnableFireworks;
  }

  DecorConfig _applySpeedMultiplier(DecorConfig config) {
    final speedMultiplier =
        widget.particleSpeedMultiplier.clamp(0.0, 6.0).toDouble();
    if ((speedMultiplier - 1.0).abs() < 0.0001) {
      return config;
    }

    final styles = [
      for (final style in config.styles)
        style.copyWith(
          minSpeed: style.minSpeed * speedMultiplier,
          maxSpeed: style.maxSpeed * speedMultiplier,
        ),
    ];

    if (!config.enableFireworks) {
      return config.copyWith(styles: styles);
    }

    return config.copyWith(
      styles: styles,
      rocketMinSpeed: config.rocketMinSpeed * speedMultiplier,
      rocketMaxSpeed: config.rocketMaxSpeed * speedMultiplier,
      sparkMinSpeed: config.sparkMinSpeed * speedMultiplier,
      sparkMaxSpeed: config.sparkMaxSpeed * speedMultiplier,
    );
  }

  DecorConfig _applySizeMultiplier(DecorConfig config) {
    final sizeMultiplier =
        widget.particleSizeMultiplier.clamp(0.2, 4.0).toDouble();
    if ((sizeMultiplier - 1.0).abs() < 0.0001) {
      return config;
    }

    final styles = [
      for (final style in config.styles)
        style.copyWith(
          minSize: style.minSize * sizeMultiplier,
          maxSize: style.maxSize * sizeMultiplier,
        ),
    ];

    if (!config.enableFireworks) {
      return config.copyWith(styles: styles);
    }

    return config.copyWith(
      styles: styles,
      rocketSize: config.rocketSize * sizeMultiplier,
      sparkMinSize: config.sparkMinSize * sizeMultiplier,
      sparkMaxSize: config.sparkMaxSize * sizeMultiplier,
    );
  }

  DecorConfig _adaptColorsForTheme(DecorConfig config) {
    final styles = [
      for (final style in config.styles)
        style.copyWith(color: _adaptColorForTheme(style.color)),
    ];

    final backdrop = config.backdrop;
    final adaptedBackdrop =
        backdrop == null ? null : _adaptBackdropForTheme(backdrop);
    final adaptedBackdrops = [
      for (final item in config.backdrops) _adaptBackdropForTheme(item),
    ];

    return config.copyWith(
      styles: styles,
      backdrop: adaptedBackdrop,
      backdrops: adaptedBackdrops,
    );
  }

  Color _adaptColorForTheme(Color color) {
    final hsl = HSLColor.fromColor(color);
    final saturationBoost = _themeBrightness == Brightness.light ? 0.18 : 0.06;
    var lightness = hsl.lightness;

    if (_themeBrightness == Brightness.light) {
      if (lightness > 0.78) {
        lightness = (lightness - 0.2).clamp(0.0, 1.0).toDouble();
      } else if (lightness < 0.18) {
        lightness = (lightness + 0.15).clamp(0.0, 1.0).toDouble();
      }
    } else {
      lightness = (lightness + 0.04).clamp(0.0, 1.0).toDouble();
    }

    final adapted = hsl
        .withSaturation(
          (hsl.saturation + saturationBoost).clamp(0.0, 1.0).toDouble(),
        )
        .withLightness(lightness)
        .toColor();
    return adapted.withValues(alpha: color.a);
  }

  DecorBackdrop _adaptBackdropForTheme(DecorBackdrop backdrop) {
    var opacity = backdrop.opacity;
    if (_themeBrightness == Brightness.light) {
      // Backdrops are subtle by default; boost slightly in light mode.
      opacity = (opacity * 1.45).clamp(0.0, 1.0).toDouble();
    }
    return backdrop.copyWith(
      color: _adaptColorForTheme(backdrop.color),
      opacity: opacity,
    );
  }

  bool _containsArabic(String value) => _arabicTextRegExp.hasMatch(value);

  bool get _showTextExplicitlyEnabled => widget._showText == true;

  bool get _showTextExplicitlyDisabled => widget._showText == false;

  bool get _showTextOmitted => widget._showText == null;

  void _resetTextSeries() {
    _textShownInCurrentSeries = false;
  }

  Duration _effectiveTextAnimationDuration() {
    final duration = _reduceMotion
        ? const Duration(milliseconds: 240)
        : widget.textAnimationDuration;
    if (duration <= Duration.zero) {
      return Duration.zero;
    }
    return duration;
  }

  void _clearTextHideSchedule({bool bumpToken = true}) {
    _textHideTimer?.cancel();
    _textHideTimer = null;
    _textHideDeadline = null;
    _textHideRemaining = null;
    if (bumpToken) {
      _textCycleToken += 1;
    }
  }

  void _scheduleTextHide({required Duration delay}) {
    if (delay <= Duration.zero) {
      _clearTextHideSchedule();
      _setTextVisible(false);
      return;
    }
    _clearTextHideSchedule(bumpToken: false);
    _textCycleToken += 1;
    final token = _textCycleToken;
    _textHideDeadline = DateTime.now().add(delay);
    _textHideTimer = Timer(delay, () {
      if (!mounted || token != _textCycleToken) {
        return;
      }
      _textHideTimer = null;
      _textHideDeadline = null;
      _textHideRemaining = null;
      _setTextVisible(false);
    });
  }

  void _pausePendingTextHideIfAny() {
    if (_textHideDeadline == null && _textHideTimer == null) {
      return;
    }
    final deadline = _textHideDeadline;
    if (deadline == null) {
      _clearTextHideSchedule(bumpToken: false);
      return;
    }
    final remaining = deadline.difference(DateTime.now());
    _textHideRemaining = remaining > Duration.zero ? remaining : Duration.zero;
    _textHideTimer?.cancel();
    _textHideTimer = null;
    _textHideDeadline = null;
  }

  void _resumePendingTextHideIfAny() {
    final remaining = _textHideRemaining;
    if (remaining == null) {
      return;
    }
    _textHideRemaining = null;
    if (remaining <= Duration.zero) {
      _clearTextHideSchedule();
      _setTextVisible(false);
      return;
    }
    _scheduleTextHide(delay: remaining);
  }

  void _startTextCycleAfterFirstFrameIfNeeded() {
    if (_didRunFirstTextCycle) {
      _startTextCycle();
      return;
    }
    _didRunFirstTextCycle = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_effectiveEnabled || _isEffectivelyNone) {
        return;
      }
      _startTextCycle();
    });
  }

  void _startPlayCycle({bool fromRepeat = false}) {
    if (_isCelebrationActive) {
      return;
    }
    if (!widget.enabled) {
      _hideText();
      return;
    }
    if (!fromRepeat) {
      _resetTextSeries();
    }
    final wasPlaying = _playing;
    _playing = true;
    _applySystemControls();
    if (!wasPlaying && _controller.config.enableFireworks) {
      // Fireworks presets can look delayed on restart because rocket spawning
      // is accumulator-based. Force an immediate cycle respawn on restart.
      _controller.system.setConfig(_controller.config, respawn: true);
    }
    _startTextCycleAfterFirstFrameIfNeeded();
    _stopTimer?.cancel();
    _repeatTimer?.cancel();
    if (widget.playDuration > Duration.zero) {
      _stopTimer = Timer(widget.playDuration, _stopPlaying);
    }
    _syncAnimation();
  }

  void _startCelebration(CelebrationPreset celebration) {
    _activeCelebration = celebration;
    _celebrationSettling = false;
    _cancelTimers();
    _resetTextSeries();
    _playing = true;
    _controller.updateConfig(_resolveConfig());
    _applySystemControls();
    _startTextCycle(force: true);
    final duration = celebration.resolvedPlayDuration;
    if (duration > Duration.zero) {
      _stopTimer = Timer(duration, _finishCelebration);
    } else {
      _finishCelebration();
      return;
    }
    _syncAnimation();
  }

  void _finishCelebration() {
    if (_activeCelebration == null) {
      return;
    }
    _cancelTimers();
    _hideText();
    if (widget.enabled && !_basePreset.isNone) {
      _celebrationSettling = false;
      _activeCelebration = null;
      _controller.updateConfig(_resolveConfig());
      _startPlayCycle();
      return;
    }
    if (widget.settleOnDisable) {
      // Keep the active celebration config while stopping spawning/wrap so
      // existing particles can naturally fall off-screen instead of vanishing.
      _celebrationSettling = true;
      _playing = false;
      _applySystemControls();
      _syncAnimation();
      return;
    }
    _celebrationSettling = false;
    _activeCelebration = null;
    _controller.updateConfig(_resolveConfig());
    _playing = false;
    _applySystemControls();
    _syncAnimation();
  }

  void _completeCelebrationSettle() {
    if (!_celebrationSettling) {
      return;
    }
    _celebrationSettling = false;
    _activeCelebration = null;
    _controller.updateConfig(_resolveConfig());
    _syncAnimation();
  }

  void _stopPlaying() {
    if (_isCelebrationActive) {
      _finishCelebration();
      return;
    }
    _playing = false;
    _applySystemControls();
    _syncAnimation();
    _repeatTimer?.cancel();
    if (widget.enabled && widget.repeatEvery != null) {
      _repeatTimer =
          Timer(widget.repeatEvery!, () => _startPlayCycle(fromRepeat: true));
    }
  }

  void _cancelTimers() {
    _stopTimer?.cancel();
    _repeatTimer?.cancel();
    _clearTextHideSchedule();
  }

  void _hideText() {
    _clearTextHideSchedule();
    _setTextVisible(false);
  }

  void _startTextCycle({bool force = false}) {
    _clearTextHideSchedule();
    final resolvedText = _resolveOverlayText();
    if (resolvedText == null || resolvedText.isEmpty || !_effectiveEnabled) {
      _setTextVisible(false);
      return;
    }

    final shouldShowOnlyOnceInSeries = widget.repeatEvery != null;
    if (shouldShowOnlyOnceInSeries && _textShownInCurrentSeries && !force) {
      _setTextVisible(false);
      return;
    }

    _setTextVisible(true);
    _textShownInCurrentSeries = true;
    if (widget.textDisplayDuration <= Duration.zero) {
      return;
    }
    final hideDelay =
        _effectiveTextAnimationDuration() + widget.textDisplayDuration;
    _scheduleTextHide(delay: hideDelay);
  }

  void _setTextVisible(bool visible) {
    if (_textVisible == visible) {
      return;
    }
    if (!mounted) {
      _textVisible = visible;
      return;
    }
    setState(() => _textVisible = visible);
  }

  String? _resolveOverlayText() {
    if (_showTextExplicitlyDisabled) {
      return null;
    }

    if (_activeCelebration != null) {
      final celebrationText = _activeCelebration!.resolvedText;
      if (celebrationText.isNotEmpty) {
        return celebrationText;
      }
    }

    if (_basePreset.isNone) {
      return null;
    }

    final custom = widget.text?.trim();
    if (custom != null && custom.isNotEmpty) {
      return custom;
    }

    if (_showTextExplicitlyEnabled) {
      return _defaultTextForPreset(_basePreset);
    }

    if (_showTextOmitted) {
      return null;
    }

    return null;
  }

  String _defaultTextForPreset(SeasonalPreset preset) {
    switch (preset.name) {
      case 'Ramadan':
        return 'Ramadan Kareem';
      case 'Eid al-Fitr':
      case 'Eid al-Adha':
        return 'Eid Mubarak';
      case 'Christmas':
        return 'Merry Christmas';
      case 'New Year':
        return 'Happy New Year';
      case 'Valentine':
        return "Happy Valentine's Day";
      case 'Halloween':
        return 'Happy Halloween';
      case 'Football Celebration':
        return 'Let the game begin';
      default:
        return preset.name;
    }
  }

  void _applySystemControls() {
    if (_playing) {
      _controller.system.setSpawningEnabled(true);
      _controller.system.setWrapEnabled(true);
      return;
    }
    if (widget.settleOnDisable) {
      _controller.system.setSpawningEnabled(false);
      _controller.system.setWrapEnabled(false);
    }
  }

  void _handleControllerTick() {
    if (!_effectiveEnabled ||
        _playing ||
        !widget.settleOnDisable ||
        _reduceMotion) {
      return;
    }
    if (!_controller.system.hasActiveParticles) {
      if (_celebrationSettling) {
        _completeCelebrationSettle();
        return;
      }
      _controller.stop();
    }
  }

  @visibleForTesting
  bool debugIsPlaying() => _playing;

  @visibleForTesting
  bool debugIsRepeatTimerActive() => _repeatTimer?.isActive ?? false;

  @visibleForTesting
  void debugStopPlayingForTest() => _stopPlaying();

  @visibleForTesting
  bool debugIsTextVisible() => _textVisible;

  @visibleForTesting
  bool debugIsCelebrationActive() => _isCelebrationActive;

  void _syncAnimation() {
    if (_isEffectivelyNone) {
      _controller.stop();
      return;
    }
    final shouldAnimate = _effectiveEnabled &&
        _controller.config.particleCount > 0 &&
        !_appPaused &&
        !_reduceMotion &&
        (_playing ||
            (widget.settleOnDisable && _controller.system.hasActiveParticles));
    if (shouldAnimate) {
      _controller.start();
    } else {
      _controller.stop();
    }
  }

  Size _resolveSize(BoxConstraints constraints) {
    final size = constraints.biggest;
    if (size.width.isFinite && size.height.isFinite) {
      return size;
    }
    return MediaQuery.sizeOf(context);
  }

  @override
  Widget build(BuildContext context) {
    final celebrationOpacity = _activeCelebration?.opacity;
    final overlayOpacity =
        (celebrationOpacity ?? widget.opacity).clamp(0.0, 1.0).toDouble();
    final effectiveShowBackdrop =
        _activeCelebration?.resolvedShowBackdrop ?? widget.showBackdrop;

    if (_isEffectivelyNone) {
      return widget.child;
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final resolvedSize = _resolveSize(constraints);
        if (resolvedSize != _lastSize &&
            resolvedSize.width > 0 &&
            resolvedSize.height > 0) {
          _lastSize = resolvedSize;
          _controller.updateBounds(resolvedSize);
        }

        final backdropOverlay = RepaintBoundary(
          child: CustomPaint(
            painter: DecorPainter(
              system: _controller.system,
              config: _controller.config,
              opacity: overlayOpacity,
              staticMode: _reduceMotion,
              paintParticles: false,
              showBackdrop: true,
              decorativeBackdropDensityMultiplier:
                  widget.decorativeBackdropDensityMultiplier,
              decorativeBackdropRows: widget.decorativeBackdropRows,
              ramadanBuntingRows: widget.ramadanBuntingRows,
            ),
            size: Size.infinite,
          ),
        );
        final particlesOverlay = RepaintBoundary(
          child: CustomPaint(
            painter: DecorPainter(
              system: _controller.system,
              config: _controller.config,
              opacity: overlayOpacity,
              staticMode: _reduceMotion,
              paintParticles: true,
              showBackdrop: false,
              decorativeBackdropDensityMultiplier:
                  widget.decorativeBackdropDensityMultiplier,
              decorativeBackdropRows: widget.decorativeBackdropRows,
              ramadanBuntingRows: widget.ramadanBuntingRows,
              repaint: _controller,
            ),
            size: Size.infinite,
          ),
        );

        final shouldShowBackdropLayer = effectiveShowBackdrop &&
            (_effectiveEnabled || widget.showBackdropWhenDisabled);
        final shouldShowParticleLayer = _effectiveEnabled;
        final shouldShowCustomBackgroundBackdrop =
            widget.backgroundBackdrop != null &&
                effectiveShowBackdrop &&
                (_effectiveEnabled || widget.showBackdropWhenDisabled);
        final overlayText = _resolveOverlayText();
        final shouldShowText =
            _effectiveEnabled && overlayText != null && overlayText.isNotEmpty;
        final clampedTextOpacity =
            widget.textOpacity.clamp(0.0, 1.0).toDouble();
        final defaultTextStyle = DefaultTextStyle.of(context).style.merge(
              const TextStyle(
                fontSize: 34,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.0,
                height: 1.2,
                decoration: TextDecoration.none,
                color: Color(0xFFFFFFFF),
                shadows: [
                  Shadow(
                    color: Color(0x55000000),
                    blurRadius: 12,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
            );
        final mergedTextStyle = defaultTextStyle.merge(widget.textStyle);
        final isArabicText =
            overlayText != null && _containsArabic(overlayText);
        final resolvedTextDirection = isArabicText
            ? TextDirection.rtl
            : (Directionality.maybeOf(context) ?? TextDirection.ltr);
        final textColor = mergedTextStyle.color ?? const Color(0xFFFFFFFF);
        final textStyle = mergedTextStyle.copyWith(
          letterSpacing: isArabicText ? 0.0 : mergedTextStyle.letterSpacing,
          decoration: TextDecoration.none,
          color: textColor.withValues(
            alpha:
                (textColor.a * clampedTextOpacity).clamp(0.0, 1.0).toDouble(),
          ),
        );
        final textAnimationDuration = _effectiveTextAnimationDuration();
        final hiddenTextOffset =
            _reduceMotion ? Offset.zero : widget.textSlideOffset;

        return Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            if (shouldShowCustomBackgroundBackdrop)
              IgnorePointer(
                ignoring: true,
                child: RepaintBoundary(child: widget.backgroundBackdrop!),
              ),
            if (shouldShowBackdropLayer)
              IgnorePointer(
                ignoring: widget.ignorePointer,
                child: backdropOverlay,
              ),
            if (shouldShowParticleLayer)
              IgnorePointer(
                ignoring: widget.ignorePointer,
                child: particlesOverlay,
              ),
            if (shouldShowText)
              IgnorePointer(
                ignoring: true,
                child: Padding(
                  padding: widget.textPadding,
                  child: Align(
                    alignment: widget.textAlignment,
                    child: AnimatedSlide(
                      duration: textAnimationDuration,
                      curve: Curves.easeOutCubic,
                      offset: _textVisible ? Offset.zero : hiddenTextOffset,
                      child: AnimatedOpacity(
                        duration: textAnimationDuration,
                        curve: Curves.easeOutCubic,
                        opacity: _textVisible ? 1.0 : 0.0,
                        child: RepaintBoundary(
                          child: Directionality(
                            textDirection: resolvedTextDirection,
                            child: Text(
                              overlayText,
                              textAlign: TextAlign.center,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: textStyle,
                            ),
                          ),
                        ),
                      ),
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
  void dispose() {
    _boundController?.removeListener(_handleCelebrationRequested);
    _cancelTimers();
    _controller.removeListener(_handleControllerTick);
    _lifecyclePause.dispose();
    _controller.dispose();
    super.dispose();
  }
}
