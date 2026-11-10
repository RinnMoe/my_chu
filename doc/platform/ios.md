# iOS 平台说明

本文档记录 MyCHU iOS 宿主的原生设计。共享 Dart 层保持平台无关；每个
平台差异点都在此归档其实现位置与理由。

## 总览

| 能力 | 实现位置 | 说明 |
| --- | --- | --- |
| 宿主入口 | `ios/Runner/AppDelegate.swift` | Flutter 引擎隐式桥接 + 全部原生插件注册 |
| 场景与 URL | `ios/Runner/SceneDelegate.swift` | `mychu://` 深链路由 |
| 液态玻璃 | `ios/Runner/GlassBridge.swift` + `lib/widgets/native_glass.dart` | iOS 26+ 原生效果，以下回退着色器 |
| 桌面小组件 | `ios/MyChuWidgets/` | WidgetKit，与 Android 共享 V1 快照契约 |
| 课程实时动态 | `ios/Runner/CourseLiveCore.swift` 等 | ActivityKit Live Activity，对齐 Android 状态机 |
| 时间提醒 | `ios/Runner/TimeReminderBridge.swift` | 本地通知；帐户凭据全部留在 Dart 侧 |
| 文件保存 | `ios/Runner/AppDelegate.swift`（MyCHUFileSavePlugin） | UIActivityViewController / UIDocumentInteractionController |

## 设计原则

1. **共享层先想清楚**。所有业务判定（登录态、内容来源、显示资格）都在
   Dart 层；原生层只做"把已经决定的事画出来"。原生代码从不启动
   Flutter 引擎、从不访问校园网络、从不持有帐户或凭据。
2. **一切从真实时间重新推导**。原生层不存"显示中"这类易腐状态；任何
   延迟唤醒都能用当前时钟恢复正确画面（Android 与 iOS 同一原则）。
3. **一处平台分支，一处归档**。Dart 侧平台分支集中在
   `lib/services/platform_compatibility_service.dart`（HostPlatform.ios）
   与少量调用点；原生差异在本文档逐条列明。

## 液态玻璃（iOS 26+ 原生效果）

- iOS 26 起走系统原生 Liquid Glass：`NativeGlassBackdrop`（UiKitView
  `mychu/glass`）承载 `UIVisualEffectView(effect: UIGlassEffect())`，
  形状按 `capsule / superellipse / rounded` 映射圆角。
- iOS 26 以下自动回退到现有 `liquid_glass_widgets` 着色器路径，两条路径
  收口在 `lib/widgets/glass_surface.dart`；玻璃组件仅
  Surface/AppBar/BottomBar/Button/Tab 五类。
- 不引入第三方玻璃包；按压反馈由 Dart 侧缩放承担（效果视图不接收
  UIKit 触摸）。

## 桌面小组件（WidgetKit）

- 主 App 通过 `mychu/desktop_widgets` 通道 `publishSnapshot` 把 V1 快照
  （与 Android `WidgetSnapshotStore.kt` 完全同构的 JSON）原子写入
  App Group `group.moe.rinn.mychu/desktop_widget_snapshot_v1.json`
  （≤2MiB，写入前用同一套解析器校验，坏快照不落盘）。
- 解析逻辑是 `TodayScheduleWidgetData.kt` / `WeekScheduleWidgetData.kt`
  的逐行为移植（含 Kotlin `String.hashCode` 的溢出复现，保证课程块
  颜色与 Android 一致）；UTC+8 业务日、recentSchedule 窗口、时段
  合并规则全部对齐。
- 有意偏差：时间显示用零填充 `HH:mm`（Kotlin 版上午为 `9:00`）。
- 刷新点复刻 Android 调度器：`min(次日零点, 下一节未结束课程 endAt)`。
- 点击小组件 → `mychu://app/feature.academic.schedule` → 深链路由直开
  课表（等价于 Android 的 `OPEN_WIDGET_TARGET` Intent）。

## 课程实时动态（ActivityKit）

Android 用常驻通知承载"即将上课/上课中"；iOS 用 Live Activity 承载，
状态机从 `courselive/` 包逐文件移植：

| Android | iOS |
| --- | --- |
| `CourseLiveCoordinator.kt` | `CourseLiveCore.swift`（纯模型 + 状态机，可单测） |
| `CourseLiveStore.kt` | `CourseLiveActivityEngine.swift`（UserDefaults，键前缀 `course_live.`） |
| `CourseLiveEngine.kt` | 同上（通道语义、generation 栅栏、划掉账本） |
| `CourseLiveActivityChannel.kt` | `CourseLiveBridge.swift`（错误码逐一对齐） |
| boundary 精确闹钟 | `BGProcessingTask moe.rinn.mychu.courseLive.boundary` |
| progress 非精确检查槽 | 保留字段不调度（进度条由系统计时视图驱动，天然精确） |
| 划掉通知 delete intent | 展示前对账：remembered 存在但活动列表缺失且未到期 → 记 24h 账本；设备重启导致的活动消失不记账 |

- 单槽显示：同一时刻至多一个课程 Live Activity；切换课程先 end 再 post。
- `status` 映射：`notifications` = 通知授权 || Live Activities 开启；
  `exact` 恒为 true（iOS 无精确闹钟权限概念，避免误显 Android 提示）；
  `promoted` = Live Activities 可用（iOS 16.2 以下为 false，设置页显示
  「锁屏实时活动」）。
- Debug 固件（`startDeveloperTest`/`stopDeveloperTest`）对齐
  `CourseLiveDeveloperTest.kt`，仅 Debug 构建可用。

## 通道一览

| 通道 | iOS 支持 | 备注 |
| --- | --- | --- |
| `mychu/app_launch` | ✓ | SceneDelegate 深链 + 通知路由 |
| `mychu/time_reminders` | ✓ | UNUserNotificationCenter |
| `mychu/file_save` | ✓ | shareText/openFile/shareFile |
| `mychu/desktop_widgets` | ✓ | App Group 快照 + WidgetCenter 刷新 |
| `mychu/course_live_activity` | ✓ | Live Activity + BGTask |
| `mychu/glass` | iOS 26+ | 原生 Liquid Glass 视图 |
| `mychu/platform_compatibility` | 不需要 | iOS 无设备级兼容开关 |
| `mychu/temporal_changes` | 不需要 | Dart 侧午夜定时器 + 生命周期已覆盖 |
| `mychu/android_device_compatibility` / `app_installer` / `app_update` / `external_app_launcher` | 有意不支持 | App Store 政策/Android 专属；Dart 门控隐藏入口 |

## 构建要求

- Xcode 26+（iOS 26 SDK，液态玻璃）、iOS 部署目标 16.0
  （flutter_onnxruntime 的 SPM 要求）。
- 桌面小组件扩展 `MyChuWidgets` 部署目标 16.0：`containerBackground`
  与课程实况（ActivityKit，16.1+）均按可用性门控，16.0 设备仍可使用
  桌面小组件。
- 真机运行需在签名能力中开启 App Group `group.moe.rinn.mychu`。
- 地图需要编译期注入 Mapbox 公开 token（与 Android CI 同一变量）：
  `flutter build ios --dart-define=MAPBOX_PUBLIC_ACCESS_TOKEN=pk.xxx`；
  CI 从仓库 Actions 变量 `MAPBOX_PUBLIC_ACCESS_TOKEN` 读取，未配置时
  其余功能不受影响。
