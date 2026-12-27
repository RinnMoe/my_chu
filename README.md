<div align="center">

<img src="logo.png" alt="Logo" width="100" style="clip-path: path('M 50.00 0.00 58.12 0.07 62.87 0.29 66.82 0.64 70.31 1.14 73.46 1.79 76.36 2.57 79.03 3.50 81.50 4.57 83.79 5.79 85.91 7.15 87.88 8.66 89.69 10.31 91.34 12.12 92.85 14.09 94.21 16.21 95.43 18.50 96.50 20.97 97.43 23.64 98.21 26.54 98.86 29.69 99.36 33.18 99.71 37.13 99.93 41.88 100.00 50.00 99.93 58.12 99.71 62.87 99.36 66.82 98.86 70.31 98.21 73.46 97.43 76.36 96.50 79.03 95.43 81.50 94.21 83.79 92.85 85.91 91.34 87.88 89.69 89.69 87.88 91.34 85.91 92.85 83.79 94.21 81.50 95.43 79.03 96.50 76.36 97.43 73.46 98.21 70.31 98.86 66.82 99.36 62.87 99.71 58.12 99.93 50.00 100.00 41.88 99.93 37.13 99.71 33.18 99.36 29.69 98.86 26.54 98.21 23.64 97.43 20.97 96.50 18.50 95.43 16.21 94.21 14.09 92.85 12.12 91.34 10.31 89.69 8.66 87.88 7.15 85.91 5.79 83.79 4.57 81.50 3.50 79.03 2.57 76.36 1.79 73.46 1.14 70.31 0.64 66.82 0.29 62.87 0.07 58.12 0.00 50.00 0.07 41.88 0.29 37.13 0.64 33.18 1.14 29.69 1.79 26.54 2.57 23.64 3.50 20.97 4.57 18.50 5.79 16.21 7.15 14.09 8.66 12.12 10.31 10.31 12.12 8.66 14.09 7.15 16.21 5.79 18.50 4.57 20.97 3.50 23.64 2.57 26.54 1.79 29.69 1.14 33.18 0.64 37.13 0.29 41.88 0.07 Z');">

<h1 align="center">MyCHU</h1>
<p align="center">
  <a href="https://github.com/RinnMoe/my_chu/releases/latest"><img src="https://img.shields.io/github/v/release/RinnMoe/my_chu?logo=github&label=GitHub&style=for-the-badge" alt="GitHub latest release"></a>
</p>
</div>

MyCHU 是为长安大学学生开发的第三方校园助手，聚合三十余项校内学习与生活服务。本仓库当前仅维护 Android 应用。

## 主要功能

- **学习与教务**：个人/班级/好友课表、桌面小组件与课程实时动态、空教室查询、课程空间与课堂直录播、图书馆 OPAC 与座位预约、第二课堂（青春长大）、畅课课件与签到、学习通、智慧树、频道资料站、考试安排、成绩、全校排课查询、实验选课、评教系统、体育系统与体测计算器。
- **校园生活与 AI**：我在长大、校历与节假日标注、通勤车与渭水专线巴士、校园邮箱、学信网、校园网自助服务、通知公告、宿舍电费、空闲充电桩、违规车牌登记、淘宝取件码、云达人、2026 长大年鉴、建言献策社区与 AI 助手「问 Yui」。
- **校园地图**：基于 Mapbox 与校内语义目录，支持跨校区地点与教室编码解析、部分教学楼室内图及外部导航唤起。

## 版本与更新日志

- 版本号与依赖以 [pubspec.yaml](pubspec.yaml) 为准，遵循 [Semantic Versioning 2.0.0](https://semver.org/)。
- 完整变更历史见 [CHANGELOG.md](CHANGELOG.md)（参考 [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/) 维护，分类为 `新增 / 变更 / 弃用 / 移除 / 修复 / 安全`）。
- 历史安装包与差分更新可通过 [GitHub Releases](https://github.com/RinnMoe/my_chu/releases) 查看。

## 本地构建与贡献

欢迎通过 Issue 或 Pull Request 反馈问题与提交改进。

- 本地配置模板与说明见 [config/README.md](config/README.md)（`supabase.example.json`、`upgradelink.example.json`）。
- 常用脚本：
  - Debug 运行/打包：`scripts/run_debug.ps1`
  - Android Release 打包：`scripts/build_android_release.ps1`
  - 校验更新日志包含目标版本：`dart run bin/release_notes.dart --check-version=<X.Y.Z>`

## 联系开发者

email: [mychu@rinn.moe](mailto:mychu@rinn.moe)

## 鸣谢

本项目开发中受到了 [HFUT-Schedule](https://github.com/Chiu-xaH/HFUT-Schedule)、[DanXi](https://github.com/DanXi-Dev/DanXi) 等项目的灵感启发，在此向他们表示感谢。

## 开源协议

本项目使用 Mozilla Public License 2.0。
