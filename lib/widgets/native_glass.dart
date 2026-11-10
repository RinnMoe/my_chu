/// iOS 26+ 原生 Liquid Glass 桥（UIGlassEffect 平台视图）。
///
/// liquid_glass_widgets 在所有平台都用着色器模拟玻璃；本桥让 iOS 26+ 直接
/// 使用系统的 UIGlassEffect：玻璃真实折射背后的原生与 Flutter 内容（包括
/// 地图等平台视图），材质与系统控件完全一致。iOS 26 以下与其它平台不可
/// 用——调用方必须先检查 [NativeGlassBridge.isSupported] 并回退到着色器实现。
library;

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

/// 原生玻璃可用性与环境探测。
class NativeGlassBridge {
  const NativeGlassBridge._();

  /// 测试注入口径；null 时按真实环境判断。
  @visibleForTesting
  static bool? overrideSupported;

  static bool get isSupported {
    final override = overrideSupported;
    if (override != null) return override;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return false;
    return iosMajorVersion >= 26;
  }

  /// iOS 主版本号；解析失败按 0（不支持）处理。
  static int get iosMajorVersion {
    final match = RegExp(r'(\d+)').firstMatch(Platform.operatingSystemVersion);
    return int.tryParse(match?.group(1) ?? '') ?? 0;
  }
}

/// 桥的玻璃轮廓参数，与 GlassBridge.swift 的解码一一对应。
class NativeGlassParams {
  const NativeGlassParams({required this.shape, required this.cornerRadius});

  /// `capsule` | `rounded` | `superellipse`。
  final String shape;
  final double cornerRadius;
}

/// 把库的 [LiquidShape] 翻译成桥参数。
NativeGlassParams nativeGlassParamsOf(LiquidShape shape) => switch (shape) {
  LiquidOval() => const NativeGlassParams(shape: 'capsule', cornerRadius: 0),
  LiquidRoundedSuperellipse(:final borderRadius) => NativeGlassParams(
    shape: 'superellipse',
    cornerRadius: borderRadius,
  ),
  LiquidRoundedRectangle(:final borderRadius) => NativeGlassParams(
    shape: 'rounded',
    cornerRadius: borderRadius,
  ),
  _ => const NativeGlassParams(shape: 'rounded', cornerRadius: 0),
};

/// 原生 Liquid Glass 背景，只渲染材质本身；前景内容由调用方叠放。
class NativeGlassBackdrop extends StatelessWidget {
  const NativeGlassBackdrop({
    super.key,
    required this.params,
    this.interactive = false,
  });

  final NativeGlassParams params;

  /// 交互玻璃（按压辉光）；被动背景保持 false，让 Flutter 独占手势。
  final bool interactive;

  @override
  Widget build(BuildContext context) {
    return UiKitView(
      viewType: 'mychu/glass',
      creationParams: <String, Object?>{
        'shape': params.shape,
        'cornerRadius': params.cornerRadius,
        'interactive': interactive,
      },
      creationParamsCodec: const StandardMessageCodec(),
    );
  }
}
