import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import '../services/debug_watermark_controller.dart';
import '../services/development_mode_service.dart';
import '../services/platform_compatibility_service.dart';
import 'course_live_test_page.dart';

import '../capabilities/dev_visibility.dart';
import 'data_demo_page.dart';

/// DEV 专用的开发调试工具入口。
class DevToolsPage extends StatelessWidget {
  const DevToolsPage({super.key, this.watermarkController});

  final DebugWatermarkController? watermarkController;

  @override
  Widget build(BuildContext context) {
    final controller = watermarkController ?? DebugWatermarkController.instance;
    final showDevItems = DevelopmentModeService.isDev;

    return Scaffold(
      appBar: AppBar(title: const Text('调试工具')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          if (!kReleaseMode) ...[
            Card(
              clipBehavior: Clip.antiAlias,
              child: ValueListenableBuilder<bool>(
                valueListenable: controller.enabled,
                builder: (context, enabled, _) {
                  return SwitchListTile(
                    key: const ValueKey('debug-watermark-switch'),
                    secondary: const Icon(Icons.branding_watermark_outlined),
                    title: const Text('调试水印'),
                    subtitle: const Text('在非 Release 构建中显示全屏斜向水印，重启后恢复开启'),
                    value: enabled,
                    onChanged: controller.setEnabled,
                  );
                },
              ),
            ),
            if (showDevItems) const SizedBox(height: 12),
          ],
          if (showDevItems)
            Card(
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  if (kDebugMode && PlatformCompatibilityService.isAndroid)
                    ListTile(
                      leading: const Icon(Icons.notifications_active_outlined),
                      title: const Text('课前通知测试'),
                      subtitle: const Text('使用虚拟课程验证系统通知'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap:
                          () => Navigator.push<void>(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const CourseLiveTestPage(),
                            ),
                          ),
                    ),
                  ListTile(
                    leading: const Icon(Icons.data_object),
                    title: const Text('数据 Demo'),
                    trailing: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        DevBadge(),
                        SizedBox(width: 8),
                        Icon(Icons.chevron_right),
                      ],
                    ),
                    onTap:
                        () => Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const DataDemoPage(),
                          ),
                        ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
