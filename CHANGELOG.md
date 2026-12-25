# Changelog · 更新日志

All notable changes to **PC Control** are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/).

本项目的重要变更均记录于此，格式参考 Keep a Changelog 与语义化版本。

## [0.1.0] — 2026-12-25

### Added / 新增

- 7 个 `pc_*` 工具：`pc_screen`、`pc_window`、`pc_mouse`、`pc_key`、`pc_clipboard`、`pc_ui`、`pc_system`。
- 常驻 Windows PowerShell 5.1 后端（`agent.ps1` + `core/input/uia/system/win32`），newline-delimited JSON over stdio，崩溃或超时后自动重启。
- 物理像素坐标体系与 Per-Monitor V2 DPI 感知，屏幕、窗口、UIA 矩形与鼠标坐标互通。
- `pc_system` 19 类动作：进程、电源、音量、亮度、通知、服务、计划任务、注册表、环境变量、网络、已安装程序、启动项、文件操作、Shell 与审计日志。
- 协议冻结在 `PROTOCOL.md`，默认删除进回收站、关机延迟 10 秒、所有写操作写入审计日志、提权只走真实 UAC。

- Seven `pc_*` tools: `pc_screen`, `pc_window`, `pc_mouse`, `pc_key`, `pc_clipboard`, `pc_ui`, `pc_system`.
- Resident Windows PowerShell 5.1 backend (`agent.ps1` + `core/input/uia/system/win32`) speaking newline-delimited JSON over stdio, transparently restarted after crashes or timeouts.
- Physical-pixel coordinate system with Per-Monitor V2 DPI awareness; screen, window, UIA rects and mouse coordinates are interchangeable.
- `pc_system` exposes 19 action families: processes, power, volume, brightness, notifications, services, scheduled tasks, registry, environment, network, installed apps, startup entries, file operations, shell and audit log.
- Wire contract frozen in `PROTOCOL.md`; deletes default to the Recycle Bin, shutdown waits 10 seconds, every write is audited and elevation only uses a real UAC prompt.

### Verified / 验证

- 全部 JavaScript 文件通过 `node --check`。
- 全部 13 个 PowerShell 脚本（后端与测试）通过 PowerShell AST 解析，0 错误。
- 发布前未自动执行会抢占真实键鼠的 GUI 回归脚本；完整回归入口为 `test\verify-all.ps1`、`check-input.ps1`、`check-uia.ps1`。

### Documentation / 文档

- 统一为 `local-desktop-control` 风格的中英双语 README 与配套文档；README 图片使用 jsDelivr CDN 地址，避免 `raw.githubusercontent.com` 不可达导致裂图。
- Bilingual README unified with the `local-desktop-control` template; README images use jsDelivr CDN URLs so they load even when `raw.githubusercontent.com` is unreachable.
- Public release sanitized: personal paths, real server credentials, private session logs and backups removed.
