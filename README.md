# 本地电脑控制 · DSH PC Control

<p align="center">
  <img src="https://cdn.jsdelivr.net/gh/qiqi0126/dsh-pc-control@main/assets/icon.png" alt="DSH PC Control icon" width="180" height="180">
</p>

<p align="center">
  <strong>让 DeepSeek Harness 直接控制本机 Windows 桌面 —— 截屏、窗口、真实键鼠、剪贴板、UI Automation 与 19 类系统操作。</strong><br>
  <strong>Give DeepSeek Harness direct control of the local Windows desktop — screenshots, windows, real mouse &amp; keyboard, clipboard, UI Automation and 19 system action families.</strong>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-2563EB.svg"></a>
  <a href="CHANGELOG.md"><img alt="DSH Plugin v0.1.0" src="https://img.shields.io/badge/dsh%20plugin-v0.1.0-7C3AED.svg"></a>
  <a href="docs/ARCHITECTURE.md"><img alt="Platform" src="https://img.shields.io/badge/platform-Windows%2010%2F11-0078D6.svg"></a>
  <a href="docs/ARCHITECTURE.md"><img alt="Runtime" src="https://img.shields.io/badge/runtime-Node.js%2022%2B-5391FE.svg"></a>
  <a href="docs/ARCHITECTURE.md"><img alt="Backend" src="https://img.shields.io/badge/backend-PowerShell%205.1-512BD4.svg"></a>
  <a href="#文档索引"><img alt="Docs" src="https://img.shields.io/badge/docs-bilingual%20%E4%B8%AD%2FEN-10B981.svg"></a>
</p>

<p align="center">
  <a href="#简体中文">简体中文</a> · <a href="#english">English</a> · <a href="PROTOCOL.md">通信协议 PROTOCOL.md</a> · <a href="docs/FAQ.md">常见问题 FAQ</a>
</p>

---

## 简体中文

### 项目简介

**本地电脑控制（dsh-pc-control）** 是一个 DeepSeek Harness（DSH）插件，让模型直接操作本机 Windows 桌面。DSH 自带 `pwsh` 与文件工具，但缺少**桌面 GUI 层**：看屏幕、点按钮、向焦点输入框打字。`pc_screen` / `pc_window` / `pc_mouse` / `pc_key` / `pc_ui` 补齐 GUI 层，`pc_clipboard` 与 `pc_system` 则覆盖剪贴板和机器本身。

- **7 个 `pc_*` 工具**：`pc_screen`、`pc_window`、`pc_mouse`、`pc_key`、`pc_clipboard`、`pc_ui`、`pc_system`，覆盖截屏、窗口、键鼠、剪贴板、UI Automation 与 19 类系统动作。
- **常驻 PowerShell 5.1 后端**：启动一次后复用，避免每次 ~1 秒冷启动；newline-delimited JSON over stdio，崩溃或超时自动重启。
- **物理像素坐标**：启动时声明 Per-Monitor V2 DPI 感知；屏幕、窗口、UIA 矩形与鼠标坐标完全互通，无需缩放换算。
- **UI Automation**：`pc_ui tree/find` 产出 `"<hwnd>/<i0>/<i1>"` 形式的 `ref`，`pc_ui act` 用 `ref` 精确操作控件；过期 `ref` 或歧义窗口会明确报错而不是猜测。
- **系统层护栏**：删除默认进回收站；关机/重启默认延迟 10 秒且可取消；提权只触发真实 UAC；所有写操作写入审计日志。
- **纯 Windows 原生依赖**：只需 Windows 自带的 Windows PowerShell 5.1 与 .NET Framework，无需安装额外运行时。

> 版本：**0.1.0** · 许可证：**MIT** · 平台：**Windows 10 / 11** · 运行时：Node.js `^22.19.0 || >=24` · 后端：Windows PowerShell 5.1（系统自带）

### 核心特性

| 工具 | 能力 | 主要动作 / 参数 |
| --- | --- | --- |
| **`pc_screen`** | 观察桌面与截屏 | `observe`（屏幕信息、光标、前台窗口、窗口列表）、`screenshot`（全屏 / 指定窗口 / 区域，保存为 PNG / JPG） |
| **`pc_window`** | 窗口管理 | `list` `info` `focus` `minimize` `maximize` `restore` `close` `move` `resize` `setbounds` `wait` |
| **`pc_mouse`** | 真实鼠标输入 | `position` `move` `click` `doubleclick` `rightclick` `middleclick` `down` `up` `drag` `scroll`；支持 `ref` + `expectName` 校验 |
| **`pc_key`** | 真实键盘输入 | `type`（Unicode 注入，支持中文与 emoji）、`press`（`ctrl+shift+s`、`ctrl+a,ctrl+c` 序列）、`down`、`up` |
| **`pc_clipboard`** | 剪贴板读写 | `get`、`set`、`clear` |
| **`pc_ui`** | UI Automation | `tree`、`find`（名称 / AutomationId / 控件类型 / 正则）、`act`（`invoke` `click` `setvalue` `toggle` `expand` `collapse` `focus` `scrollintoview`） |
| **`pc_system`** | 机器级控制（19 类动作） | 进程、电源、音量、亮度、通知、服务、计划任务、注册表、环境变量、网络、已安装程序、启动项、文件操作、Shell、审计日志等 |

| 机制 | 说明 |
| --- | --- |
| **常驻后端** | 一个懒启动并复用的 Windows PowerShell 5.1 进程；JSON 按行读写；异常退出或超时后自动重启，调用方无感。 |
| **Win32 P/Invoke** | 通过 `Add-Type` C# 5 调用 `SendInput`、`EnumWindows`、`BitBlt` / `PrintWindow`、`DwmGetWindowAttribute` 等原生 API。 |
| **DPI 一致** | 全部坐标为物理像素；Per-Monitor V2 DPI 感知让截屏、窗口矩形、UIA 边界与鼠标注入共享同一坐标系。 |
| **协议冻结** | 字段、错误码与 `ref` 语义完整记录在 [PROTOCOL.md](PROTOCOL.md)，Node 侧与 PowerShell 侧共同遵守。 |
| **可配置护栏** | `enabled`、`confirmBeforeAction`、`allowWindowClose`、`allowPowerActions`、`allowShell` 与各项超时可调；`screenshotDir` 可指定截图目录。 |
| **审计日志** | 所有写操作追加到 `%LOCALAPPDATA%\\dsh-pc-control\\audit.jsonl`，可经 `pc_system action=audit` 读取。 |
| **双语完整文档** | 本 README、`README.zh.md`、`PROTOCOL.md` 与 `docs/` 三份文档覆盖安装、协议、架构、测试和排障。 |

### 实测验证摘要

2026-12-25 发布前执行的检查：

- **JavaScript 语法**：`index.js`、`lib/backend.js`、`lib/errors.js`、`lib/render.js`、`lib/render-system.js`、`lib/tools.js` 等全部通过 `node --check`。
- **PowerShell 语法**：`backend/` 下 6 个脚本与 `test/` 下 7 个脚本共 **13 个 `.ps1`** 全部通过 PowerShell AST 解析，**0 错误**；后端与测试脚本保持纯 ASCII，兼容 Windows PowerShell 5.1 的 ANSI 解析行为。
- **GUI 回归脚本随仓库提供**：`test\\verify-all.ps1`（静态检查 + 后端握手 + 逐项 op 的 PASS/FAIL）、`test\\check-input.ps1`、`test\\check-uia.ps1` 及配套目标窗口。发布前未自动执行这些脚本，因为它们会打开真实窗口、抢占键鼠并发送真实输入。

完整说明见 [docs/TESTING.md](docs/TESTING.md)。

### 系统要求 / Requirements

- **操作系统**：Windows 10 或 Windows 11（x64 推荐）
- **运行时**：DeepSeek Harness（Node.js `^22.19.0 || >=24`）；DSH 版本 `>=0.2.0-rc.2`
- **后端**：Windows PowerShell 5.1（系统自带）与 .NET Framework；无需额外安装
- **桌面会话**：DSH 必须运行在当前登录用户的交互桌面（session 1）；服务 / 计划任务 / 其他用户会话（session 0）无法正确截图
- **权限**：普通桌面操作无需管理员；操作提权窗口时 DSH 需以相同或更高完整性级别运行；提权启动始终弹真实 UAC
- **可选**：为 `pc_ui` 目标使用支持 UI Automation 的应用；不支持 UIA 的应用可回退到截图 + 坐标点击

> 不支持 macOS / Linux；不支持锁屏、安全桌面（UAC 弹窗、Ctrl+Alt+Del）或跨虚拟桌面的隐藏窗口。完整配置键见 [README.zh.md](README.zh.md)。

### 安装与启用

#### 方式 A：从源码加入 DSH profile

```powershell
dsh plugin --profile desktop add "<插件绝对路径>\dsh-pc-control"
```

然后**重启 DeepSeek Harness**，新会话中即可看到全部七个 `pc_*` 工具。

卸载：

```powershell
dsh plugin --profile desktop remove dsh-pc-control
```

#### 方式 B：从 Release 下载完整包

从 [Releases](https://github.com/qiqi0126/dsh-pc-control/releases/latest) 下载 `dsh-pc-control-v0.1.0.zip` 与 `SHA256SUMS-dsh-pc-control.txt`，解压到任意目录后执行上面的 `dsh plugin add <解压目录>`。

#### 方式 C：配置插件开关

在 DSH 插件配置中按需调整（默认值即安全起点）：

| 配置键 | 默认值 | 含义 |
| --- | --- | --- |
| `enabled` | `true` | 设为 `false` 时不注册任何 `pc_*` 工具 |
| `confirmBeforeAction` | `false` | 每次真实输入 / 关闭窗口前请求审批 |
| `allowWindowClose` | `true` | 设为 `false` 时拒绝 `pc_window action=close` |
| `allowPowerActions` | `true` | 设为 `false` 时拒绝 `pc_system action=power` |
| `allowShell` | `true` | 设为 `false` 时拒绝 `pc_system action=shell` |
| `screenshotDir` | 系统临时目录 | 默认截图输出目录 |
| `maxUiNodes` / `maxDepth` | `400` / `6` | 单次 `pc_ui tree` 的节点与深度上限 |
| `timeoutMs` / `screenshotTimeoutMs` / `uiTimeoutMs` / `systemTimeoutMs` | `15000` / `30000` / `25000` / `45000` | 各类操作的超时 |
| `startupTimeoutMs` / `waitTimeoutMs` | `25000` / `8000` | 后端握手与窗口等待超时 |

### 快速开始

#### 冒烟测试（安装重启后逐条执行）

1. `pc_screen` `action=observe` —— 返回 `screen.width/height`、`windows` 列表与 `env.interactive=true`。
2. `pc_screen` `action=screenshot` —— 返回 PNG 路径；用 `read_image` 打开应看到真实桌面。
3. `pc_window` `action=list` —— 列出窗口标题、进程名与矩形。
4. `pc_clipboard` `action=get` —— 读取当前剪贴板内容。
5. `pc_ui` `action=tree` —— 获取记事本 / 计算器等窗口的控件树。

若第 2 步全黑，请确认 DSH 运行在交互桌面会话（见 [docs/FAQ.md](docs/FAQ.md)）。

#### 推荐调用模式

```text
1. pc_screen action=observe                      # 先观察：屏幕尺寸、前台窗口
2. pc_window action=focus hwnd=<目标窗口>          # 聚焦目标
3. pc_ui action=tree hwnd=<目标窗口>               # 读控件树，拿 ref
4. pc_ui action=act ref="<hwnd>/0/3" act=invoke    # 优先用 UIA 精确操作
5. pc_key  action=type text="你好"                 # Unicode 注入，中文与 emoji 可直接输入
6. pc_screen action=screenshot                    # 操作后验证结果
```

#### `pc_system` 的 19 类动作

`action` 选择域，带子动作的域再传 `op`（例如 `action=volume op=set level=40`）：

| action | 作用 | 关键参数 |
| --- | --- | --- |
| `info` | 主机 / 用户 / 管理员状态、CPU、内存、卷、显示器 | — |
| `processes` / `process` | 进程列表 / 单进程详情（路径、命令行、内存、模块） | `name` `limit` `sortBy` / `pid` `name` |
| `run` / `kill` | 启动程序、打开文件或 URL / 结束进程 | `program` `arguments` `wait` `elevated` / `pid` `name` `force` |
| `power` | 关机 / 重启 / 取消 / 注销 / 睡眠 / 休眠 / 锁屏 / 熄屏亮屏 | `op` `delaySeconds` |
| `volume` / `brightness` | 主音量读写 / 笔记本屏幕亮度读写 | `op` `level` `step` |
| `notify` | Toast 通知 | `title` `message` |
| `service` / `task` | Windows 服务 / 计划任务的列出与启停 | `op` `name` `filter` |
| `registry` / `env` | 注册表读写删 / 环境变量读写 | `op` `path` `name` `value` `type` / `scope` |
| `network` / `installed` / `startup` | 网卡、IP、网关、DNS、连接 / 已安装程序 / 启动项 | `filter` |
| `fileop` | 列出 / 搜索 / 属性 / 建目录 / 复制 / 移动 / 重命名 / 删除 / 打开 | `op` `path` `destination` `pattern` `permanent` |
| `shell` / `audit` | 运行 PowerShell 并返回 stdout/stderr/退出码 / 读取写操作审计日志 | `command` `timeoutMs` `workDir` / `limit` |

### 命令速览

本插件没有独立 CLI；以下为 7 个模型工具与开发检查命令：

| 分类 | 工具 / 命令 | 作用 |
| --- | --- | --- |
| 观察 | `pc_screen` | `observe` 桌面信息 / `screenshot` 截屏 |
| 窗口 | `pc_window` | 枚举、聚焦、最小化 / 最大化 / 还原、移动、关闭、等待 |
| 鼠标 | `pc_mouse` | 移动、点击、双击、右键、中键、拖拽、滚轮、相对位置 |
| 键盘 | `pc_key` | Unicode 输入、组合键、按下 / 抬起 |
| 剪贴板 | `pc_clipboard` | 读取 / 写入 / 清空 |
| UIA | `pc_ui` | 控件树、查找、`ref` 精确操作 |
| 系统 | `pc_system` | 19 类动作（进程、电源、音量、服务、注册表、文件、Shell、审计等） |
| 语法检查 | `node --check index.js` | 检查入口脚本 |
| 静态回归 | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\\verify-all.ps1` | 静态检查 + 握手 + 逐项 op（会发送真实输入） |

### 架构总览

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

- **`index.js`**：插件入口，读取配置并注册工具；`lib/tools.js` 定义 7 个工具的 schema 与调用参数；`lib/backend.js` 负责启动、握手、按行 JSON 通信、超时与自动重启。
- **`lib/render.js` / `lib/render-system.js`**：把结构化结果渲染成模型易读的文本 / 表格；`lib/errors.js` 统一错误码与中文提示。
- **`backend/agent.ps1`**：常驻后端入口；`core.ps1`（屏幕与窗口）、`input.ps1`（键鼠）、`uia.ps1`（UI Automation）、`system.ps1`（19 类系统动作）、`win32.ps1`（P/Invoke 声明）。
- **协议**：[PROTOCOL.md](PROTOCOL.md) 冻结字段、错误码与 `ref` 语义；完整设计见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

### 安全与可靠性

- **输入是真实的**：每次点击和按键都会落到真实桌面并抢占焦点；不要在代理工作时同时使用同一键鼠。优先传 `--fg-*` 同类校验 / `ref` + `expectName` 并在操作后截图验证。
- **系统层会真的改动电脑**：`pc_system` 可结束进程、停止服务、写注册表、删除文件、关机。不确定时关闭 `allowPowerActions` / `allowShell` / `allowWindowClose`，或开启 `confirmBeforeAction`。
- **护栏而非审批**：删除默认进回收站（`permanent=true` 才永久删除）；关机 / 重启默认延迟 10 秒并可 `op=cancel`；提权只弹真实 UAC；所有写操作追加到 `%LOCALAPPDATA%\\dsh-pc-control\\audit.jsonl`。
- **不猜测**：`pc_ui` 的 `ref` 过期返回 `E_STALE_REF`；窗口选择器无匹配或匹配多个返回 `E_NO_WINDOW` / `E_AMBIGUOUS_WINDOW`，不会静默退化到前台窗口。
- **最小权限**：不以管理员身份运行 DSH 也可以完成大多数操作；需要操作提权窗口或执行 `run elevated=true` 时由真实 UAC 弹窗决定。
- **本地闭环**：插件与后端只在本机通过 stdio 通信，不发起网络请求、不上传截图或剪贴板内容。
- **私密报告**：安全问题请按 [SECURITY.md](SECURITY.md) 私下反馈，不要在 Issue 粘贴截图中的隐私内容或审计日志。

### 目录结构

```text
dsh-pc-control/
├── index.js                   # DSH 插件入口：配置 schema 与工具注册
├── lib/
│   ├── tools.js               # 7 个 pc_* 工具定义与 schema
│   ├── backend.js             # 常驻 PowerShell 后端管理（启动 / 握手 / 重启）
│   ├── render.js / render-system.js  # 结果渲染
│   └── errors.js              # 错误码与中文提示
├── backend/
│   ├── agent.ps1              # 常驻后端入口（stdio JSON 行协议）
│   ├── core.ps1               # 截屏 / 窗口管理
│   ├── input.ps1              # 鼠标 / 键盘注入
│   ├── uia.ps1                # UI Automation 树 / 查找 / 操作
│   ├── system.ps1             # 19 类系统动作与审计
│   └── win32.ps1              # Win32 P/Invoke 声明
├── test/                      # verify-all / check-input / check-uia 与目标窗口脚本
├── locale/                    # en.json / zh.json 插件菜单文案
├── docs/                      # ARCHITECTURE.md / TESTING.md / FAQ.md（中英双语）
├── assets/icon.png            # 512×512 项目图标
├── icon.svg                   # DSH 插件图标
├── cordis.patch.yml           # bundle 注册（无敏感配置）
├── package.json               # 元数据、导出与 DSH bundle 声明
├── PROTOCOL.md                # 冻结的通信协议、错误码与 ref 语义
├── README.md                  # 本文件（中英双语）
├── README.zh.md               # 完整中文详细说明
├── CHANGELOG.md / CONTRIBUTING.md / SECURITY.md / AGENTS.md
├── LICENSE                    # MIT License
└── .github/                   # CI 工作流、Issue 与 PR 模板
```

### 文档索引

| 文档 | 内容 | 语言 |
| --- | --- | --- |
| [README.zh.md](README.zh.md) | 完整中文说明：工具、19 类系统动作、配置、排障 | 简体中文 |
| [PROTOCOL.md](PROTOCOL.md) | 冻结的通信协议、字段、错误码与 `ref` 语义 | 中英双语 |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | 常驻后端、Win32、UIA 与配置设计 | 中英双语 |
| [docs/TESTING.md](docs/TESTING.md) | 静态检查结果与 GUI 回归入口 | 中英双语 |
| [docs/FAQ.md](docs/FAQ.md) | 黑屏截图、UIA 为空、错误码、UIPI 与审计 | 中英双语 |
| [CHANGELOG.md](CHANGELOG.md) | 版本记录与验证结果 | 中英双语 |
| [CONTRIBUTING.md](CONTRIBUTING.md) | 贡献流程与规范 | 中英双语 |
| [SECURITY.md](SECURITY.md) | 安全模型、权限边界与报告方式 | 中英双语 |
| [AGENTS.md](AGENTS.md) | 面向 AI 编程代理的仓库约定 | 中英双语 |
| [LICENSE](LICENSE) | MIT License | English |

### 开发与测试

```powershell
# 语法检查（全部 JS）
node --check index.js
Get-ChildItem lib -Filter *.js | ForEach-Object { node --check $_.FullName }

# 静态回归：检查后端脚本纯 ASCII、AST 可解析、启动握手并逐项执行 op
powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\verify-all.ps1

# 输入与 UIA 专项回归（会打开目标窗口并发送真实输入）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\check-input.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\check-uia.ps1
```

- **CI**：`.github/workflows/ci.yml` 在 `windows-latest` 上对 Node 文件执行 `node --check`，并对 `backend/*.ps1` 与 `test/*.ps1` 做纯 ASCII 检查与 PowerShell AST 解析。
- **修改约定**：改工具字段或错误码时同步更新 `PROTOCOL.md`、`lib/tools.js`、`backend/*.ps1` 与文档；后端脚本保持 Windows PowerShell 5.1 兼容，纯 ASCII 的脚本不要引入非 ASCII 字符；中英文文档同步更新。
- **注意**：`test\\verify-all.ps1` 及专项脚本会真实操作桌面，运行时不要同时使用电脑。

### 已知限制与注意事项

- **仅 Windows**：依赖 Windows PowerShell 5.1、Win32 P/Invoke、UI Automation 与 .NET Framework，不支持 macOS / Linux。
- **必须交互桌面**：DSH 必须运行在已登录用户的交互桌面（session 1），否则截屏为黑、输入无效。
- **UIPI 边界**：非管理员 DSH 无法向管理员窗口注入输入；请以相同或更高权限运行 DSH。
- **UIA 覆盖有限**：游戏、部分 Electron / Qt 应用与完全自绘界面不提供 UIA 控件树，只能回退到截屏 + 坐标点击。
- **无审批时护栏不是拦截**：`confirmBeforeAction` 默认 `false`，删除 / 关机等保护是事后或延迟护栏，不阻止动作本身；请按需开启审批或关闭危险域。
- **真实焦点竞争**：运行时会抢占前台焦点；不要与手动操作并行。
- **无跨虚拟桌面能力**：看不到也不操作其他虚拟桌面上的隐藏窗口。
- **发布前未执行真实 GUI 回归**：本次发布验证了 JS 语法与 PowerShell AST；完整 GUI 回归需在交互桌面手动执行 `test\\verify-all.ps1`。

### 贡献与反馈

欢迎提交 Issue 与 Pull Request。提交前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)、[SECURITY.md](SECURITY.md) 与 [AGENTS.md](AGENTS.md)，保持中英文档同步，并附上 Windows 版本、DSH 版本、复现步骤与脱敏后的错误信息。请勿在 Issue 中粘贴屏幕截图里的隐私内容、剪贴板文本或审计日志。安全问题请通过 GitHub 私密漏洞报告渠道反馈。

### 许可证

本项目采用 [MIT License](LICENSE) 开源。Copyright © 2026 qiqi0126。

### 免责声明

本插件会向当前 Windows 桌面发送真实的鼠标与键盘输入，并可结束进程、修改注册表、删除文件、启停服务或关闭计算机，具有真实的系统改动能力。使用者应确保自己有权操作目标电脑与目标应用，并对自动化动作的后果负责。作者不对因误操作、焦点被抢占、权限配置、第三方软件行为、数据丢失或设备中断造成的任何损失承担责任。请先在测试环境验证，并仅在受信任的会话与已授权电脑上使用。

---

## English

### Overview

**DSH PC Control (`dsh-pc-control`)** is a DeepSeek Harness (DSH) plugin that lets the model drive the local Windows desktop directly. DSH already ships a shell tool (`pwsh`) and file tools; what it lacks is the **desktop GUI layer**: seeing the screen, clicking a button, typing into a focused field. `pc_screen` / `pc_window` / `pc_mouse` / `pc_key` / `pc_ui` cover that layer, while `pc_clipboard` and `pc_system` cover the clipboard and the machine itself.

- **Seven `pc_*` tools**: `pc_screen`, `pc_window`, `pc_mouse`, `pc_key`, `pc_clipboard`, `pc_ui`, `pc_system`, spanning screenshots, windows, mouse and keyboard, clipboard, UI Automation and 19 system action families.
- **Resident PowerShell 5.1 backend**: started lazily and reused to avoid a ~1 s cold start per call; newline-delimited JSON over stdio; automatically restarted after crashes or timeouts.
- **Physical-pixel coordinates**: declares Per-Monitor V2 DPI awareness at startup; screen, window, UIA rectangles and injected mouse coordinates are fully interchangeable with no scaling math.
- **UI Automation**: `pc_ui tree/find` yields `"<hwnd>/<i0>/<i1>"` refs and `pc_ui act` operates controls precisely; stale refs and ambiguous windows fail loudly instead of guessing.
- **System-layer guard rails**: deletes default to the Recycle Bin; shutdown/restart waits 10 seconds and can be cancelled; elevation only triggers a real UAC prompt; every write is audited.
- **Native Windows only**: needs only Windows PowerShell 5.1 and .NET Framework that ship with Windows — no extra runtime to install.

> Version: **0.1.0** · License: **MIT** · Platform: **Windows 10 / 11** · Runtime: Node.js `^22.19.0 || >=24` · Backend: Windows PowerShell 5.1 (built in)

### Key Features

| Tool | Capability | Main actions / parameters |
| --- | --- | --- |
| **`pc_screen`** | Observe the desktop and capture screenshots | `observe` (screen info, cursor, foreground window, window list), `screenshot` (full screen / a window / a region, PNG / JPG) |
| **`pc_window`** | Window management | `list` `info` `focus` `minimize` `maximize` `restore` `close` `move` `resize` `setbounds` `wait` |
| **`pc_mouse`** | Real mouse input | `position` `move` `click` `doubleclick` `rightclick` `middleclick` `down` `up` `drag` `scroll`; supports `ref` + `expectName` verification |
| **`pc_key`** | Real keyboard input | `type` (Unicode injection — CJK and emoji work), `press` (`ctrl+shift+s`, sequences like `ctrl+a,ctrl+c`), `down`, `up` |
| **`pc_clipboard`** | Clipboard read/write | `get`, `set`, `clear` |
| **`pc_ui`** | UI Automation | `tree`, `find` (name / AutomationId / control type / regex), `act` (`invoke` `click` `setvalue` `toggle` `expand` `collapse` `focus` `scrollintoview`) |
| **`pc_system`** | Machine-wide control (19 action families) | processes, power, volume, brightness, notifications, services, scheduled tasks, registry, environment, network, installed apps, startup entries, file operations, shell, audit log and more |

| Mechanism | Details |
| --- | --- |
| **Resident backend** | One lazily started, reused Windows PowerShell 5.1 process; JSON lines over stdio; transparent restart after crashes or timeouts. |
| **Win32 P/Invoke** | Calls `SendInput`, `EnumWindows`, `BitBlt` / `PrintWindow`, `DwmGetWindowAttribute` and other native APIs through `Add-Type` C# 5. |
| **DPI consistency** | Every coordinate is a physical pixel; Per-Monitor V2 awareness makes capture, window rects, UIA bounds and injected mouse coordinates share one frame. |
| **Frozen protocol** | Fields, error codes and `ref` semantics are documented in [PROTOCOL.md](PROTOCOL.md) and shared by the Node and PowerShell sides. |
| **Configurable guard rails** | `enabled`, `confirmBeforeAction`, `allowWindowClose`, `allowPowerActions`, `allowShell` and per-domain timeouts; `screenshotDir` sets the capture directory. |
| **Audit log** | Every write is appended to `%LOCALAPPDATA%\\dsh-pc-control\\audit.jsonl` and readable via `pc_system action=audit`. |
| **Complete bilingual docs** | This README, `README.zh.md`, `PROTOCOL.md` and three `docs/` files cover installation, protocol, architecture, testing and troubleshooting. |

### Verified Test Summary

Checks run before publication on 2026-12-25:

- **JavaScript syntax**: `index.js`, `lib/backend.js`, `lib/errors.js`, `lib/render.js`, `lib/render-system.js`, `lib/tools.js` and the rest all pass `node --check`.
- **PowerShell syntax**: all **13 `.ps1` files** — 6 under `backend/` and 7 under `test/` — parse with **0 PowerShell AST errors**; backend and test scripts stay pure ASCII, matching Windows PowerShell 5.1's ANSI parsing behavior on BOM-less scripts.
- **GUI regression scripts included**: `test\\verify-all.ps1` (static checks + backend handshake + per-op PASS/FAIL), `test\\check-input.ps1`, `test\\check-uia.ps1` and target windows. They were not auto-run during publishing because they open real windows, take over input and send real keystrokes and clicks.

Full notes in [docs/TESTING.md](docs/TESTING.md).

### 系统要求 / Requirements

- **OS**: Windows 10 or Windows 11 (x64 recommended)
- **Runtime**: DeepSeek Harness (Node.js `^22.19.0 || >=24`); DSH version `>=0.2.0-rc.2`
- **Backend**: Windows PowerShell 5.1 and .NET Framework (both built into Windows); nothing else to install
- **Desktop session**: DSH must run in the logged-in interactive desktop (session 1); services, scheduled tasks or other user sessions (session 0) cannot capture correctly
- **Permissions**: ordinary desktop actions need no admin; to operate elevated windows, run DSH at the same or higher integrity level; elevated launches always show a real UAC prompt
- **Optional**: target apps that implement UI Automation for `pc_ui`; apps without UIA can use screenshot + coordinate clicks as a fallback

> macOS / Linux are not supported. Lock screens, secure desktops (UAC prompts, Ctrl+Alt+Del) and windows hidden on other virtual desktops are out of scope. See [README.zh.md](README.zh.md) for the full configuration table.

### Installation

#### Option A — Add from source to a DSH profile

```powershell
dsh plugin --profile desktop add "<absolute-path>\dsh-pc-control"
```

Then **restart DeepSeek Harness**; all seven `pc_*` tools appear in the next session.

Uninstall:

```powershell
dsh plugin --profile desktop remove dsh-pc-control
```

#### Option B — Download the release package

Download `dsh-pc-control-v0.1.0.zip` and `SHA256SUMS-dsh-pc-control.txt` from [Releases](https://github.com/qiqi0126/dsh-pc-control/releases/latest), extract anywhere and run the `dsh plugin add <extracted-dir>` command above.

#### Option C — Configure plugin switches

| Key | Default | Meaning |
| --- | --- | --- |
| `enabled` | `true` | When `false`, none of the seven `pc_*` tools are registered |
| `confirmBeforeAction` | `false` | Ask for approval before every real input / window close |
| `allowWindowClose` | `true` | When `false`, `pc_window action=close` is refused |
| `allowPowerActions` | `true` | When `false`, `pc_system action=power` is refused |
| `allowShell` | `true` | When `false`, `pc_system action=shell` is refused |
| `screenshotDir` | system temp | Default screenshot output directory |
| `maxUiNodes` / `maxDepth` | `400` / `6` | Node and depth cap for a single `pc_ui tree` |
| `timeoutMs` / `screenshotTimeoutMs` / `uiTimeoutMs` / `systemTimeoutMs` | `15000` / `30000` / `25000` / `45000` | Per-domain timeouts |
| `startupTimeoutMs` / `waitTimeoutMs` | `25000` / `8000` | Backend handshake and window wait timeouts |

### Quick Start

#### Smoke test (after install and restart)

1. `pc_screen` `action=observe` — returns `screen.width/height`, a `windows` list and `env.interactive=true`.
2. `pc_screen` `action=screenshot` — returns a PNG path; open it with `read_image` and you should see your real desktop.
3. `pc_window` `action=list` — windows with titles, process names and rectangles.
4. `pc_clipboard` `action=get` — reads the current clipboard.
5. `pc_ui` `action=tree` — control tree for a window (Notepad / Calculator are good targets).

If step 2 is entirely black, confirm DSH is running in the interactive desktop session (see [docs/FAQ.md](docs/FAQ.md)).

#### Recommended call pattern

```text
1. pc_screen action=observe                      # observe first: screen size, foreground window
2. pc_window action=focus hwnd=<target>          # focus the target
3. pc_ui action=tree hwnd=<target>               # read the control tree, get refs
4. pc_ui action=act ref="<hwnd>/0/3" act=invoke  # prefer precise UIA actions
5. pc_key  action=type text="hello"              # Unicode injection; CJK and emoji work
6. pc_screen action=screenshot                   # verify the result after acting
```

#### The 19 `pc_system` action families

`action` selects the domain; domains with sub-actions take an `op` (e.g. `action=volume op=set level=40`):

| action | Purpose | Key parameters |
| --- | --- | --- |
| `info` | Host / user / admin state, CPU, memory, volumes, displays | — |
| `processes` / `process` | Process list / one process in detail (path, command line, memory, modules) | `name` `limit` `sortBy` / `pid` `name` |
| `run` / `kill` | Launch a program, open a file or URL / end processes | `program` `arguments` `wait` `elevated` / `pid` `name` `force` |
| `power` | Shutdown / restart / cancel / logoff / sleep / hibernate / lock / screen off/on | `op` `delaySeconds` |
| `volume` / `brightness` | Master volume read/write / laptop panel brightness read/write | `op` `level` `step` |
| `notify` | Toast notification | `title` `message` |
| `service` / `task` | Windows services / scheduled tasks list and control | `op` `name` `filter` |
| `registry` / `env` | Registry read/write/delete / environment variables | `op` `path` `name` `value` `type` / `scope` |
| `network` / `installed` / `startup` | Adapters, IPs, gateways, DNS, connections / installed apps / startup entries | `filter` |
| `fileop` | list / search / props / mkdir / copy / move / rename / delete / open | `op` `path` `destination` `pattern` `permanent` |
| `shell` / `audit` | Run PowerShell and return stdout/stderr/exit code / read the write audit log | `command` `timeoutMs` `workDir` / `limit` |

### Command Overview

The plugin has no standalone CLI; these are the seven model tools plus development checks:

| Category | Tool / command | Purpose |
| --- | --- | --- |
| Observe | `pc_screen` | `observe` desktop info / `screenshot` capture |
| Windows | `pc_window` | enumerate, focus, minimize / maximize / restore, move, close, wait |
| Mouse | `pc_mouse` | move, click, double-click, right/middle click, drag, scroll, position |
| Keyboard | `pc_key` | Unicode typing, key combos, down / up |
| Clipboard | `pc_clipboard` | get / set / clear |
| UIA | `pc_ui` | control tree, find, precise `ref` actions |
| System | `pc_system` | 19 action families (processes, power, volume, services, registry, files, shell, audit, ...) |
| Syntax check | `node --check index.js` | check the entry script |
| Static regression | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\\verify-all.ps1` | static checks + handshake + per-op checks (sends real input) |

### Architecture Overview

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

- **`index.js`**: plugin entry, reads config and registers tools; `lib/tools.js` defines the seven tool schemas and call arguments; `lib/backend.js` handles spawning, handshake, JSON-line transport, timeouts and restarts.
- **`lib/render.js` / `lib/render-system.js`**: render structured results as model-friendly text / tables; `lib/errors.js` centralizes error codes and Chinese messages.
- **`backend/agent.ps1`**: resident backend entry; `core.ps1` (screen and windows), `input.ps1` (mouse/keyboard), `uia.ps1` (UI Automation), `system.ps1` (19 system action families), `win32.ps1` (P/Invoke declarations).
- **Protocol**: [PROTOCOL.md](PROTOCOL.md) freezes fields, error codes and `ref` semantics; see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full design.

### Security & Reliability

- **The input is real**: every click and keystroke lands on the actual desktop and steals focus; do not use the same keyboard and mouse while the agent works. Prefer refs + `expectName`, and capture a screenshot to verify after acting.
- **`pc_system` really changes the machine**: it can end processes, stop services, write the registry, delete files and shut down. When unsure, disable `allowPowerActions` / `allowShell` / `allowWindowClose` or enable `confirmBeforeAction`.
- **Guard rails, not approvals**: deletes go to the Recycle Bin unless `permanent=true`; shutdown/restart waits 10 seconds and can be aborted with `op=cancel`; elevation only uses a real UAC prompt; every write is appended to `%LOCALAPPDATA%\\dsh-pc-control\\audit.jsonl`.
- **Never guesses**: stale `pc_ui` refs return `E_STALE_REF`; window selectors matching nothing or several windows return `E_NO_WINDOW` / `E_AMBIGUOUS_WINDOW` instead of silently falling back to the foreground window.
- **Least privilege**: running DSH non-elevated covers most actions; elevated windows and `run elevated=true` are gated by a real UAC prompt.
- **Local loop only**: plugin and backend communicate over stdio on this machine; no network requests, no upload of screenshots or clipboard contents.
- **Private reporting**: report security issues privately per [SECURITY.md](SECURITY.md); never paste private screenshot content or audit logs into an issue.

### Repository Layout

```text
dsh-pc-control/
├── index.js                   # DSH plugin entry: config schema and tool registration
├── lib/
│   ├── tools.js               # seven pc_* tool definitions and schemas
│   ├── backend.js             # resident PowerShell backend (spawn / handshake / restart)
│   ├── render.js / render-system.js  # result rendering
│   └── errors.js              # error codes and messages
├── backend/
│   ├── agent.ps1              # resident backend entry (stdio JSON-line protocol)
│   ├── core.ps1               # screenshots / window management
│   ├── input.ps1              # mouse / keyboard injection
│   ├── uia.ps1                # UI Automation tree / find / act
│   ├── system.ps1             # 19 system action families + audit
│   └── win32.ps1              # Win32 P/Invoke declarations
├── test/                      # verify-all / check-input / check-uia + target windows
├── locale/                    # en.json / zh.json menu strings
├── docs/                      # ARCHITECTURE.md / TESTING.md / FAQ.md (bilingual)
├── assets/icon.png            # 512×512 project icon
├── icon.svg                   # DSH plugin icon
├── cordis.patch.yml           # bundle registration (no sensitive config)
├── package.json               # metadata, exports and DSH bundle declaration
├── PROTOCOL.md                # frozen wire protocol, error codes and ref semantics
├── README.md                  # This file (bilingual)
├── README.zh.md               # Full Chinese detailed guide
├── CHANGELOG.md / CONTRIBUTING.md / SECURITY.md / AGENTS.md
├── LICENSE                    # MIT License
└── .github/                   # CI workflow, issue and PR templates
```

### Documentation Index

| Document | Contents | Language |
| --- | --- | --- |
| [README.zh.md](README.zh.md) | Full Chinese guide: tools, 19 system actions, config, troubleshooting | 简体中文 |
| [PROTOCOL.md](PROTOCOL.md) | Frozen wire protocol, fields, error codes and `ref` semantics | 中文 + English |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Resident backend, Win32, UIA and configuration design | 中文 + English |
| [docs/TESTING.md](docs/TESTING.md) | Static check results and GUI regression entry points | 中文 + English |
| [docs/FAQ.md](docs/FAQ.md) | Black screenshots, empty UIA, error codes, UIPI and audit | 中文 + English |
| [CHANGELOG.md](CHANGELOG.md) | Version history and verification results | 中文 + English |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Contribution flow and conventions | 中文 + English |
| [SECURITY.md](SECURITY.md) | Security model, permission boundary and reporting | 中文 + English |
| [AGENTS.md](AGENTS.md) | Repository conventions for AI coding agents | 中文 + English |
| [LICENSE](LICENSE) | MIT License | English |

### Development & Testing

```powershell
# Syntax checks (all JS)
node --check index.js
Get-ChildItem lib -Filter *.js | ForEach-Object { node --check $_.FullName }

# Static regression: pure-ASCII check, AST parse, handshake and per-op PASS/FAIL
powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\verify-all.ps1

# Input and UIA regressions (open target windows and send real input)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\check-input.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\check-uia.ps1
```

- **CI**: `.github/workflows/ci.yml` runs `node --check` on JS files on `windows-latest`, plus pure-ASCII and PowerShell AST parsing for `backend/*.ps1` and `test/*.ps1`.
- **Editing conventions**: when changing tool fields or error codes, update `PROTOCOL.md`, `lib/tools.js`, `backend/*.ps1` and the docs together; backend scripts must stay Windows PowerShell 5.1 compatible and ASCII-only scripts must remain ASCII; keep Chinese and English docs in sync.
- **Note**: `test\\verify-all.ps1` and the specialized scripts operate the real desktop — do not use the computer while they run.

### Known Limitations

- **Windows only**: depends on Windows PowerShell 5.1, Win32 P/Invoke, UI Automation and .NET Framework; macOS / Linux are not supported.
- **Interactive desktop required**: DSH must run in the logged-in user's interactive desktop (session 1); otherwise captures are black and input does nothing.
- **UIPI boundary**: a non-elevated DSH cannot inject input into elevated windows; run DSH at the same or higher integrity level.
- **Limited UIA coverage**: games, some Electron / Qt apps and custom-drawn UIs expose no UIA tree; fall back to screenshots + coordinate clicks.
- **Guard rails are not approvals by default**: `confirmBeforeAction` defaults to `false`; Recycle Bin deletes and delayed shutdown are after-the-fact or delayed guard rails, not blockers. Enable approval or disable risky domains as needed.
- **Real focus contention**: running it takes the foreground; do not work manually on the same machine at the same time.
- **No cross-virtual-desktop support**: hidden windows on other virtual desktops cannot be seen or driven.
- **No live GUI regression in this release**: publication verified JS syntax and PowerShell AST parsing; run `test\\verify-all.ps1` manually in an interactive desktop for the full GUI regression.

### Contributing & Feedback

Issues and Pull Requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md) and [AGENTS.md](AGENTS.md) first, keep Chinese and English docs in sync, and include Windows version, DSH version, reproduction steps and redacted error output. Never paste private screenshot content, clipboard text or audit logs into an issue. Report security issues through GitHub private vulnerability reporting.

### License

Released under the [MIT License](LICENSE). Copyright © 2026 qiqi0126.

### Disclaimer

This plugin sends real mouse and keyboard input to the active Windows desktop and can end processes, modify the registry, delete files, start or stop services and shut down the computer — it has real system-changing capability. Users must ensure they are authorized to operate the target computer and applications and are responsible for the consequences of automated actions. The authors accept no liability for loss caused by misuse, stolen focus, permission configuration, third-party software behavior, data loss or device interruption. Validate in a test environment first, and use it only in trusted sessions on authorized computers.

---

## 更多项目 · More Projects

**qiqi0126** 持续发布 DeepSeek Harness 插件、Windows 桌面自动化、Agent 技能与独立游戏。浏览全部项目与中英双语介绍：[github.com/qiqi0126](https://github.com/qiqi0126)

**qiqi0126** keeps shipping DeepSeek Harness plugins, Windows desktop automation, agent skills and indie games. Browse every project with bilingual docs at [github.com/qiqi0126](https://github.com/qiqi0126).
