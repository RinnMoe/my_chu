import 'dart:ui' show ImageFilter;
import "package:flutter/material.dart";
import "package:liquid_glass_widgets/liquid_glass_widgets.dart";

import "../theme/app_glass.dart";
import "native_glass.dart";

/// Background-only frosted material, with no refraction, rim or specular strokes.
/// Interactive controls use AppGlassButton for the full liquid effect.
///
/// iOS 26+ 上材质由原生 UIGlassEffect 提供（NativeGlassBackdrop），其余平台
/// 用 BackdropFilter/着色器回退。
class AppGlassSurface extends StatelessWidget {
  const AppGlassSurface({
    super.key,
    required this.shape,
    required this.child,
    this.platformViewBackdrop = false,
    this.bottomFadeExtent = 0,
  });

  /// 玻璃轮廓，例如 `LiquidOval()` 或 `LiquidRoundedSuperellipse`。
  final LiquidShape shape;

  /// 叠在玻璃之上的内容。
  final Widget child;

  /// 地图平台视图使用更深的染色，确保浅色地图上的前景对比度。
  final bool platformViewBackdrop;

  /// Extends only the material below a fixed header, without moving its content.
  final double bottomFadeExtent;

  @override
  Widget build(BuildContext context) {
    final tint = AppGlassMaterial.backgroundTintFor(
      Theme.of(context).colorScheme,
      platformViewBackdrop: platformViewBackdrop,
    );
    if (NativeGlassBridge.isSupported) {
      // iOS 26+：材质交给系统原生玻璃，染色与渐隐逻辑保持与着色器路径一致。
      final glassParams = nativeGlassParamsOf(shape);
      return Stack(
        clipBehavior: Clip.none,
        fit: StackFit.passthrough,
        children: [
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            bottom: -bottomFadeExtent,
            child: IgnorePointer(
              child:
                  bottomFadeExtent > 0
                      ? Stack(
                        fit: StackFit.expand,
                        children: [
                          NativeGlassBackdrop(params: glassParams),
                          LayoutBuilder(
                            builder:
                                (context, constraints) => DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      colors: [
                                        tint,
                                        tint,
                                        tint.withValues(alpha: 0),
                                      ],
                                      stops: [
                                        0,
                                        ((constraints.maxHeight -
                                                    bottomFadeExtent) /
                                                constraints.maxHeight)
                                            .clamp(0.0, 1.0),
                                        1,
                                      ],
                                    ),
                                  ),
                                ),
                          ),
                        ],
                      )
                      : ClipPath(
                        clipper: ShapeBorderClipper(
                          shape: shape.toOutlinedBorder(),
                        ),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            NativeGlassBackdrop(params: glassParams),
                            ColoredBox(color: tint),
                          ],
                        ),
                      ),
            ),
          ),
          child,
        ],
      );
    }
    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.passthrough,
      children: [
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          bottom: -bottomFadeExtent,
          child: IgnorePointer(
            child:
                bottomFadeExtent > 0
                    ? Stack(
                      fit: StackFit.expand,
                      children: [
                        const ProgressiveBlur(
                          maxSigma: AppGlassMaterial.backgroundBlur,
                        ),
                        LayoutBuilder(
                          builder:
                              (context, constraints) => DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      tint,
                                      tint,
                                      tint.withValues(alpha: 0),
                                    ],
                                    stops: [
                                      0,
                                      ((constraints.maxHeight -
                                                  bottomFadeExtent) /
                                              constraints.maxHeight)
                                          .clamp(0.0, 1.0),
                                      1,
                                    ],
                                  ),
                                ),
                              ),
                        ),
                      ],
                    )
                    : ClipPath(
                      clipper: ShapeBorderClipper(
                        shape: shape.toOutlinedBorder(),
                      ),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(
                          sigmaX: AppGlassMaterial.backgroundBlur,
                          sigmaY: AppGlassMaterial.backgroundBlur,
                        ),
                        child: ColoredBox(color: tint),
                      ),
                    ),
          ),
        ),
        child,
      ],
    );
  }
}

/// Project settings and semantics around the library's native liquid button.
class AppGlassButton extends StatelessWidget {
  const AppGlassButton({
    super.key,
    required this.child,
    required this.onPressed,
    required this.tooltip,
    this.onLongPress,
    this.width,
    this.height = 44,
    this.shape = const LiquidRoundedRectangle(borderRadius: 22),
    this.mapBackdrop = false,
    this.transparent = false,
  });
  final Widget child;
  final VoidCallback? onPressed;
  final VoidCallback? onLongPress;
  final String tooltip;
  final double? width;
  final double height;
  final LiquidShape shape;

  /// 地图上的按钮增加遮光底色，着色器不可用时回退为实时磨砂。
  final bool mapBackdrop;
  final bool transparent;

  @override
  Widget build(BuildContext context) {
    // iOS 26+ 且非透明样式时走系统原生玻璃按钮（GlassButton 为着色器模拟）。
    if (!transparent && NativeGlassBridge.isSupported) {
      return _NativeGlassButton(
        onPressed: onPressed,
        onLongPress: onLongPress,
        tooltip: tooltip,
        width: width,
        height: height,
        params: nativeGlassParamsOf(shape),
        child: IconTheme.merge(
          data: IconThemeData(color: Theme.of(context).colorScheme.onSurface),
          child: child,
        ),
      );
    }
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onLongPress: onPressed == null ? null : onLongPress,
        child: GlassButton.custom(
          onTap: onPressed ?? () {},
          enabled: onPressed != null,
          label: tooltip,
          width: width,
          height: height,
          shape: shape,
          // Disabled opacity layers cannot capture the refractive backdrop.
          quality:
              onPressed == null
                  ? GlassQuality.minimal
                  : AppGlassMaterial.quality,
          useOwnLayer: true,
          platformViewBackdrop:
              mapBackdrop && !ImageFilter.isShaderFilterSupported,
          settings: AppGlassMaterial.settingsFor(
            Theme.of(context).colorScheme,
            mapBackdrop: mapBackdrop,
          ),
          style:
              transparent
                  ? GlassButtonStyle.transparent
                  : GlassButtonStyle.filled,
          child: IconTheme.merge(
            data: IconThemeData(color: Theme.of(context).colorScheme.onSurface),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// iOS 26+ 原生玻璃按钮：UIGlassEffect 背板 + Dart 按压缩放。
///
/// 效果视图被 Flutter 内容覆盖，收不到 UIKit 触摸，因此不开启
/// UIGlassEffect.isInteractive，按压反馈由本组件的缩放动画承担。
class _NativeGlassButton extends StatefulWidget {
  const _NativeGlassButton({
    required this.onPressed,
    required this.onLongPress,
    required this.tooltip,
    required this.width,
    required this.height,
    required this.params,
    required this.child,
  });

  final VoidCallback? onPressed;
  final VoidCallback? onLongPress;
  final String tooltip;
  final double? width;
  final double height;
  final NativeGlassParams params;
  final Widget child;

  @override
  State<_NativeGlassButton> createState() => _NativeGlassButtonState();
}

class _NativeGlassButtonState extends State<_NativeGlassButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    return Tooltip(
      message: widget.tooltip,
      child: GestureDetector(
        onTap: widget.onPressed,
        onLongPress: enabled ? widget.onLongPress : null,
        onTapDown:
            enabled ? (_) => setState(() => _pressed = true) : null,
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        child: AnimatedScale(
          scale: _pressed ? 0.96 : 1,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
          child: Opacity(
            opacity: enabled ? 1 : 0.5,
            child: SizedBox(
              width: widget.width,
              height: widget.height,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: IgnorePointer(
                      child: NativeGlassBackdrop(
                        params: widget.params,
                      ),
                    ),
                  ),
                  Center(child: widget.child),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
