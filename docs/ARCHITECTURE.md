# 架构说明 · Architecture

## 简体中文

`dsh-pc-control` 是 DSH 的本地 Windows 桌面控制插件，由 Node.js 侧工具定义与一个常驻 Windows PowerShell 5.1 后端组成。

```text
DSH 进程（Node.js）                         常驻子进程（Windows PowerShell 5.1）
┌──────────────────────┐  stdin JSON 行   ┌──────────────────────────────┐
│ index.js             │ ───────────────▶ │ backend/agent.ps1            │
│ lib/tools.js  (7 工具)│                  │  ├─ core.ps1   截屏 / 窗口    │
│ lib/backend.js        │ ◀─────────────── │  ├─ input.ps1  鼠键注入      │
│ lib/render-*.js       │  stdout JSON 行  │  ├─ uia.ps1    UIA 树/查找/操作│
│ lib/errors.js         │                  │  └─ system.ps1 19 类系统动作  │
└──────────────────────┘                  │     win32.ps1  P/Invoke 声明  │
                                          └──────────────────────────────┘
```

### 关键设计

- **常驻后端**：避免每次调用冷启动 PowerShell；按行读写 JSON，崩溃或超时后杀掉并在下一次调用时透明重启。
- **真实 Win32**：通过 `Add-Type` C# 5 P/Invoke 调用 `SendInput`、`EnumWindows`、`BitBlt` / `PrintWindow`、`DwmGetWindowAttribute`；启动时声明 Per-Monitor V2 DPI 感知，所有坐标为物理像素。
- **UI Automation**：使用系统 `UIAutomationClient`；元素用 `"<hwnd>/<i0>/<i1>"` 形式的 `ref` 定位，`pc_ui tree/find` 后再 `pc_ui act`。过期 `ref` 返回 `E_STALE_REF`，窗口歧义返回 `E_AMBIGUOUS_WINDOW`。
- **协议冻结**：工具字段、错误码与 `ref` 语义集中记录在 `PROTOCOL.md`，Node 侧与 PowerShell 侧都按此实现。
- **系统层护栏**：删除默认进回收站；关机/重启默认延迟 10 秒且可 `cancel`；提权只触发真实 UAC；所有写操作追加到 `%LOCALAPPDATA%\dsh-pc-control\audit.jsonl`。
- **配置开关**：`enabled`、`confirmBeforeAction`、`allowWindowClose`、`allowPowerActions`、`allowShell` 与各组超时均可在 DSH 插件配置中调整。

## English

`dsh-pc-control` is a DSH plugin for local Windows desktop control, pairing Node.js tool definitions with a resident Windows PowerShell 5.1 backend.

```text
DSH process (Node.js)                     resident child (Windows PowerShell 5.1)
┌──────────────────────┐  stdin JSON lines ┌──────────────────────────────┐
│ index.js             │ ───────────────▶ │ backend/agent.ps1            │
│ lib/tools.js  (7 tools)│                 │  ├─ core.ps1   screen/window │
│ lib/backend.js        │ ◀─────────────── │  ├─ input.ps1  mouse/keyboard│
│ lib/render-*.js       │  stdout JSON lines│  ├─ uia.ps1    UIA tree/act  │
│ lib/errors.js         │                  │  └─ system.ps1 19 system ops │
└──────────────────────┘                  │     win32.ps1  P/Invoke      │
                                          └──────────────────────────────┘
```

Key decisions: a resident backend avoids PowerShell cold starts and restarts transparently after crashes or timeouts; real Win32 P/Invoke (`SendInput`, `EnumWindows`, `BitBlt`/`PrintWindow`, `DwmGetWindowAttribute`) with Per-Monitor V2 DPI awareness and physical-pixel coordinates; system `UIAutomationClient` with `"<hwnd>/<i0>/<i1>"` element refs and loud `E_STALE_REF` / `E_AMBIGUOUS_WINDOW` errors; a frozen wire contract in `PROTOCOL.md`; guard rails (Recycle Bin deletes, 10 s shutdown delay with cancel, real UAC only, append-only audit log); and configuration switches for confirmation and dangerous domains.
