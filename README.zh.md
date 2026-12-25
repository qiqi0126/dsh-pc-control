# dsh-pc-control —— 让 DeepSeek 直接操控这台电脑

DeepSeek Harness 已经有 `pwsh`（跑命令）和文件读写工具，缺的是**桌面 GUI 操作**能力。
这个插件补上那一层：截屏看屏幕、管理窗口、真实注入鼠标键盘、读写剪贴板、遍历 UI Automation 控件树。

再往上补一层**系统总控**（`pc_system`）：进程启停、电源、音量亮度、Windows 服务、计划任务、
注册表、环境变量、网络、已装软件、开机启动、文件操作、命令执行与操作台账。

装上之后，模型可以自己"看"屏幕、自己点按钮、自己打字，也能直接管这台机器的系统状态，
不需要你手动复制粘贴或替它敲命令。

> 仅支持 **Windows**。后端要求 Windows PowerShell 5.1（系统自带，无需另装）。

---

## 七个工具

| 工具 | 作用 | 主要 action |
|---|---|---|
| `pc_screen` | 看桌面态势 / 截图 | `observe`（屏幕信息 + 光标 + 前台窗口 + 窗口列表）、`screenshot`（全屏 / 指定窗口 / 指定矩形，存成 png/jpg） |
| `pc_window` | 窗口管理 | `list` `info` `focus` `minimize` `maximize` `restore` `close` `move` `resize` `setbounds` `wait` |
| `pc_mouse` | 鼠标 | `position` `move` `click` `doubleclick` `rightclick` `middleclick` `down` `up` `drag` `scroll` |
| `pc_key` | 键盘 | `type`（走 Unicode 注入，中文/emoji 都能打）、`press`（`ctrl+shift+s`、`ctrl+a,ctrl+c` 序列）、`down`、`up` |
| `pc_clipboard` | 剪贴板 | `get` `set` `clear` |
| `pc_ui` | UI Automation | `tree`（控件树）、`find`（按名称/AutomationId/类型/正则找控件）、`act`（`invoke` `click` `setvalue` `toggle` `expand` `collapse` `focus` `scrollintoview`） |
| `pc_system` | 系统总控 | 见下方《pc_system 的 19 个动作》 |

坐标全部是**物理像素**，屏幕坐标、窗口矩形、`pc_ui` 返回的控件矩形、鼠标注入坐标可以直接互相代入，不需要自己缩放。

---

## pc_system 的 19 个动作

`pc_system` 用 `action` 选领域，需要子动作的领域再给 `op`（例如 `action=volume op=set level=40`）。

| action | 作用 | 关键参数 |
|---|---|---|
| `info` | 系统概览：主机/用户/是否管理员/CPU/内存/磁盘/显示器 | — |
| `processes` | 进程列表 | `name` `limit` `sortBy` |
| `process` | 单进程详情（路径、命令行、内存、模块） | `pid` 或 `name` |
| `run` | 启动程序 / 打开文件 / 打开网址 | `program` `arguments` `workDir` `wait` `elevated` `hidden` |
| `kill` | 结束进程 | `pid` 或 `name`、`force` |
| `power` | 关机/重启/取消/注销/睡眠/休眠/锁屏/关屏/亮屏 | `op`、`delaySeconds` |
| `volume` | 音量读写 | `op=get/set/up/down/mute/unmute/toggle`、`level`、`step` |
| `brightness` | 屏幕亮度（笔记本内屏；外接屏通常不支持） | `op=get/set`、`level` |
| `notify` | 系统通知（Toast） | `title` `message` |
| `service` | Windows 服务：列出/启停/重启 | `op`、`name`、`filter` |
| `task` | 计划任务：列出/运行/结束/删除/启停用 | `op`、`name`、`filter` |
| `registry` | 注册表读/写/删 | `op`、`path`（`HKCU\...`）、`name`、`value`、`type` |
| `env` | 环境变量读/写/删/列 | `op`、`name`、`value`、`scope` |
| `network` | 网卡、IP、网关、DNS、已建立连接 | — |
| `installed` | 已安装程序 | `filter` |
| `startup` | 开机启动项（Run 键 + 启动文件夹） | — |
| `fileop` | 文件操作：列目录/搜索/属性/建目录/复制/移动/重命名/删除/打开 | `op`、`path`、`destination`、`pattern`、`permanent` |
| `shell` | 执行 PowerShell 命令，拿回 stdout/stderr/退出码 | `command`、`timeoutMs`、`workDir` |
| `audit` | 操作台账：查看本插件做过的写操作 | `limit` |

几个刻意的设计取舍：

- **删除默认进回收站。** `fileop op=delete` 只有显式 `permanent=true` 才永久删除，误删还能捞回来。
- **关机/重启默认延迟 10 秒并可取消。** 避免模型一句话把会话和自己一起弄死；`op=cancel` 撤销。
- **写操作全部留台账。** 落到 `%LOCALAPPDATA%\dsh-pc-control\audit.jsonl`，一条 JSON 一行，
  记时间、动作、参数、结果。事后可查、可追责，`action=audit` 直接读。
- **提权不会偷偷发生。** `run elevated=true` 会弹 UAC 让**你**决定，插件不绕过 UAC。
- **失败给中文原因。** 权限不足、服务不存在、显示器不支持亮度等，都会翻成一句话告诉你怎么办。

---

## 安装

在 DeepSeek Harness 里（或终端里）执行：

```powershell
dsh plugin --profile desktop add "<插件绝对路径>\dsh-pc-control"
```

然后**重启 DeepSeek Harness**。重启后对话里应该能看到 `pc_screen` 等 6 个工具。

卸载：

```powershell
dsh plugin --profile desktop remove dsh-pc-control
```

---

## 装完先验一下

让模型按这个顺序跑一遍，能全过就说明桌面控制链路是通的：

1. `pc_screen` `action=observe` —— 应返回 `screen.width/height`、`windows` 列表（能看到你当前开着的窗口）、`env.interactive=true`
2. `pc_screen` `action=screenshot` —— 返回一个 png 路径；再让模型用 `read_image` 打开它，画面应该是你真实的桌面
3. `pc_window` `action=list` —— 窗口列表里有标题、进程名、矩形
4. `pc_clipboard` `action=get` —— 能读到你剪贴板里的内容
5. `pc_ui` `action=tree` —— 对某个窗口输出控件树（记事本、计算器这类标准控件最典型）
6. `pc_system` `action=info` —— 返回真实的主机名、CPU 型号、内存与磁盘；`isAdmin` 说明当前是否提权
7. `pc_system` `action=volume` —— 返回当前音量百分比；改一下再读，数字要跟着变
8. `pc_system` `action=audit` —— 能看到前面几步里所有写操作的台账

如果第 2 步截出来是纯黑，见下面「常见问题」第一条。

---

## 工作原理

```
DSH 进程                         常驻子进程
┌──────────────┐   stdin  JSON   ┌────────────────────────┐
│ lib/tools.js │ ──────────────► │ powershell.exe          │
│ (7 个工具)    │                 │   agent.ps1             │
│ lib/backend.js│ ◄────────────── │   ├─ core.ps1  屏幕/窗口 │
└──────────────┘   stdout JSON   │   ├─ input.ps1 键鼠      │
                                 │   ├─ uia.ps1   控件树    │
                                 │   └─ system.ps1 系统总控  │
                                 └────────────────────────┘
```

- 启动时拉起**一个常驻的 Windows PowerShell 5.1 进程**，行分隔 JSON 通信，一次启动多次调用（省掉每次几秒的启动开销）。
- 后端用 P/Invoke（`Add-Type`）直连 Win32：`SendInput` 注入、`EnumWindows` 枚举、`BitBlt`/`PrintWindow` 抓屏、`DwmGetWindowAttribute` 取准确窗口边界。
- UI Automation 走系统自带的 `UIAutomationClient`，元素用 `"<hwnd>/<i0>/<i1>"` 形式的 **ref** 寻址，模型先 `tree`/`find` 拿 ref，再 `act` 操作。
- 进程启动时声明 DPI 感知（Per-Monitor V2），所以坐标不会被系统偷偷缩放。
- 后端崩溃/超时会自动杀掉并在下次调用时重启。
- 协议细节（字段、错误码、ref 规则）见 [PROTOCOL.md](PROTOCOL.md)。

---

## 配置项

在 DSH 的插件配置里改（`Config`）：

| 键 | 默认 | 说明 |
|---|---|---|
| `enabled` | `true` | 关掉后 7 个工具全部不注册 |
| `confirmBeforeAction` | `false` | 打开后每次真实键鼠/关窗动作前会弹审批（谨慎场景用） |
| `allowWindowClose` | `true` | 关掉后 `pc_window action=close` 会被拒绝，防止模型乱关窗口 |
| `allowPowerActions` | `true` | 关掉后 `pc_system action=power`（关机/重启/注销/睡眠/锁屏）会被拒绝 |
| `allowShell` | `true` | 关掉后 `pc_system action=shell` 会被拒绝；其余系统动作不受影响 |
| `screenshotDir` | 空（系统临时目录） | 截图默认落盘目录 |
| `maxUiNodes` | `400` | 单次 `pc_ui tree` 的节点上限（防爆） |
| `maxDepth` | `6` | `pc_ui tree` 的默认最大深度 |
| `timeoutMs` | `15000` | 普通桌面操作超时 |
| `screenshotTimeoutMs` | `30000` | 截图超时 |
| `uiTimeoutMs` | `25000` | UI Automation 操作超时 |
| `systemTimeoutMs` | `45000` | `pc_system` 系统动作（进程/服务/注册表/软件列表）超时 |
| `waitTimeoutMs` | `8000` | `pc_window action=wait` 默认等待时长 |
| `startupTimeoutMs` | `25000` | 后端 PowerShell 启动握手超时 |

---

## 注意事项

- **这是真实的鼠标键盘。** 模型点下去的每一下都是真的，会抢你的焦点、会往你正在用的窗口里打字。让它干活时别同时抢同一台机器的键盘鼠标。
- **`pc_system` 也是真的在改系统。** 它能结束进程、停服务、写注册表、删文件、关机。把手交出去之前，先想清楚你是否接受这个授权范围；不确定就把 `allowPowerActions` / `allowShell` 关掉，或打开 `confirmBeforeAction`。
- **高危操作有护栏，但不是审批。** 删文件默认进回收站、关机默认延迟 10 秒、提权必走 UAC、所有写操作进台账——这些是**事后可追**的设计，不是"停下来问你"。审批已关掉的会话里，模型点下去就执行了。
- **优先用 `ref` 而不是裸坐标。** `pc_ui find` 拿到 ref 后交给 `pc_mouse`（带 `expectName` 做校验）比写死 `x/y` 稳得多——窗口一动坐标就废了，ref 会报 `E_STALE_REF` 让你重新枚举。
- **`pc_ui` 的窗口选择。** 给 `hwnd` 最准，也可以给 `title` 子串或 `pid`。只要给了选择器却解析不到（或命中多个），后端会直接报 `E_NO_WINDOW` / `E_AMBIGUOUS_WINDOW`，**不会**退回前台窗口乱操作；一个选择器都不给时才用前台窗口。
- **关窗前先确认。** 除非你很确定，建议把 `allowWindowClose` 设为 `false`，让模型只能最小化。
- **管理能力受限于当前权限。** `info.isAdmin=false` 时，停服务、写 HKLM、改系统环境变量会失败并给出中文原因；需要那些能力就让 DSH 以管理员身份启动，或让模型用 `run elevated=true` 单次提权。
- **后端必须与 DSH 在同一个交互式桌面会话里。** 详见下一条。

---

## 常见问题

**截图是全黑的？**
后端进程不在交互式桌面会话里（或者目标窗口开了硬件加速的独占全屏）。本插件要求 DSH 本身跑在你的登录桌面会话（Session 1）里；如果 DSH 以服务、计划任务、「以其他用户身份」运行，它会看到另一个 Session 0 桌面，截屏必黑。

**`pc_ui tree` 返回的控件很少 / 空？**
说明目标程序没有实现 UI Automation（游戏、部分 Electron/Qt 应用、自绘界面都是这样）。这种情况退回 `pc_screen screenshot` + `pc_mouse` 按坐标点。

**提示 `E_NO_WINDOW` / `E_AMBIGUOUS_WINDOW`？**
标题子串没命中，或者命中多个。先用 `pc_window list` 看真实标题，拿到 `hwnd` 再传。

**提示 `E_STALE_REF`？**
界面变了，旧 ref 失效。重新 `pc_ui tree`/`find` 即可。

错误码、字段、ref 语义的完整清单见 [PROTOCOL.md](PROTOCOL.md)。

---

## 许可

MIT，见 [LICENSE](LICENSE)。
