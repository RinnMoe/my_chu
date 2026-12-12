import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:liquid_glass_widgets/liquid_glass_widgets.dart";

import "../services/host_platform.dart";
import "../theme/system_ui_style.dart";
import "glass_surface.dart";

/// “功能”“选项”这类一级页面是否隐藏玻璃标题。
///
/// iOS（含 Mac 上运行的 iOS 版）的玻璃标题栏会遮挡首屏内容，这些页面在 iOS 上
/// 不显示标题，内容让开系统安全区；Android 保持原有标题栏。
bool get hidesGlassPageTitle => HostPlatform.current == HostPlatform.ios;

/// 贴边直角玻璃标题栏。
///
/// 玻璃只做背景：标题、动作、系统状态栏样式与滚动行为仍由 [AppBar] 决定。
/// 页面用 `Scaffold(extendBodyBehindAppBar: true)` 让滚动内容穿到栏后；AppBar
/// 自身背景透明，才能看到玻璃与后面的内容。
class AppGlassAppBar extends StatelessWidget implements PreferredSizeWidget {
  /// 玻璃向栏底延伸的渐隐高度；页面首屏内容需预留出这段距离。
  static const double bottomFadeExtent = 32;

  const AppGlassAppBar({
    super.key,
    this.title,
    this.actions,
    this.leading,
    this.automaticallyImplyLeading = true,
    this.centerTitle,
    this.titleSpacing,
    this.systemOverlayStyle,
    this.flexibleSpace,
    this.bottom,
  });

  final Widget? title;
  final List<Widget>? actions;
  final Widget? leading;
  final bool automaticallyImplyLeading;
  final bool? centerTitle;
  final double? titleSpacing;
  final SystemUiOverlayStyle? systemOverlayStyle;
  final Widget? flexibleSpace;
  final PreferredSizeWidget? bottom;

  AppBar _bar(SystemUiOverlayStyle effectiveOverlayStyle) => AppBar(
    title: title,
    actions: actions,
    leading: leading,
    automaticallyImplyLeading: automaticallyImplyLeading,
    // 与安卓平台保持一致：标题靠左，不跟随 iOS 的平台默认居中。
    centerTitle: centerTitle ?? false,
    titleSpacing: titleSpacing,
    systemOverlayStyle: effectiveOverlayStyle,
    flexibleSpace: flexibleSpace,
    bottom: bottom,
    // 玻璃是唯一表面：AppBar 不画底色、tint 或滚动阴影。
    backgroundColor: Colors.transparent,
    surfaceTintColor: Colors.transparent,
    elevation: 0,
    scrolledUnderElevation: 0,
    forceMaterialTransparency: true,
  );

  @override
  Size get preferredSize =>
      Size.fromHeight(kToolbarHeight + (bottom?.preferredSize.height ?? 0));

  @override
  Widget build(BuildContext context) {
    final effectiveOverlayStyle =
        systemOverlayStyle ?? appSystemUiOverlayStyleForTheme(Theme.of(context));
    return AppGlassSurface(
      shape: const LiquidRoundedRectangle(borderRadius: 0),
      bottomFadeExtent: AppGlassAppBar.bottomFadeExtent,
      child: _bar(effectiveOverlayStyle),
    );
  }
}

/// 折叠后固定在顶部的根页面玻璃标题栏。
class AppGlassSliverAppBar extends StatelessWidget {
  const AppGlassSliverAppBar({
    super.key,
    required this.title,
    this.systemOverlayStyle,
  });

  final String title;
  final SystemUiOverlayStyle? systemOverlayStyle;

  @override
  Widget build(BuildContext context) => SliverAppBar(
    pinned: true,
    expandedHeight: 112,
    toolbarHeight: 64,
    systemOverlayStyle:
        systemOverlayStyle ??
        appSystemUiOverlayStyleForTheme(Theme.of(context)),
    backgroundColor: Colors.transparent,
    surfaceTintColor: Colors.transparent,
    elevation: 0,
    scrolledUnderElevation: 0,
    forceMaterialTransparency: true,
    flexibleSpace: AppGlassSurface(
      shape: const LiquidRoundedRectangle(borderRadius: 0),
      bottomFadeExtent: AppGlassAppBar.bottomFadeExtent,
      child: FlexibleSpaceBar(
        titlePadding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
        expandedTitleScale: 1,
        title: Text(title, style: Theme.of(context).textTheme.headlineSmall),
      ),
    ),
  );
}
