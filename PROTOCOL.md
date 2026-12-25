# dsh-pc-control / COMPUTER-BACKEND PROTOCOL (frozen v1)
#
# 这个文件是 Node 侧（lib/backend.js、lib/tools.js）与 PowerShell 侧
# （backend/*.ps1）之间唯一的接口契约。任何一侧改动都必须先改这里。
#
# ── 传输 ──────────────────────────────────────────────────────────────
# 常驻进程：powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File agent.ps1
# stdin  : 每行一个 UTF-8 JSON 请求
# stdout : 每行一个 UTF-8 JSON 响应（除此之外 stdout 上不允许出现任何字节）
# stderr : 人类可读的诊断信息，Node 侧只收集不解析
#
# 请求：{"id":"<string>","op":"<op>","args":{...}}
# 成功：{"id":"<same>","ok":true,"result":{...}}
# 失败：{"id":"<same>","ok":false,"error":{"code":"E_XXX","message":"..."}}
#
# 首行握手（进程启动后立即输出，不等请求）：
# {"ready":true,"protocol":1,"psVersion":"5.1...","pid":1234,"dpiAware":true,
#  "uia":true,"interactive":true}
# ── op 路由 ───────────────────────────────────────────────────────────
# agent.ps1 按 op 分派到四个模块，模块必须实现 <Module>Op 函数：
#   core.ps1   -> function Invoke-CoreOp   ([string]$Op, [hashtable]$Args)
#   input.ps1  -> function Invoke-InputOp  ([string]$Op, [hashtable]$Args)
#   uia.ps1    -> function Invoke-UiaOp    ([string]$Op, [hashtable]$Args)
#   system.ps1 -> function Invoke-SystemOp ([hashtable]$OpArgs)
# 这些函数只返回 [ordered]@{}（会被原样放进 result），失败一律 throw。
#
# `system` 是唯一"单 op 多动作"的模块：外层 op 恒为 "system"，真正的领域由
# args.action 决定（19 个：info/processes/process/run/kill/power/volume/
# brightness/notify/service/task/registry/env/network/installed/startup/
# fileop/shell/audit）。其中需要二级动作的领域（power/volume/brightness/
# service/task/registry/env/fileop）用 args.op 表达子动作，避免与 args.action
# 抢同一个键。system.ps1 中的所有入口函数必须是 advanced function
# ([CmdletBinding()])：简单函数里的 $Args 是 PowerShell 自动变量，会顶掉同名参数。
#
# 破坏性动作（run/kill/power/volume 变更/service/task/registry/env/fileop 写入/
# shell）会向 %LOCALAPPDATA%\dsh-pc-control\audit.jsonl 追加一行 JSON。台账写入
# 是 best-effort：失败不抛错、不阻断动作。
# 需要错误码时 throw [PcOpException]::new('E_XXX','人话说明')（定义在 win32.ps1）。
#
# !! 必须写成 advanced function !!  —— `$Args` 是 SIMPLE function 的自动变量，
#    普通 `function F { param([hashtable]$Args) }` 无法绑定（实参会被当成
#    Object[] 抛 "Cannot convert System.Object[] to System.Collections.Hashtable"）。
#    正确形状（模块入口与其内部任何接收 hashtable 的辅助函数都一样）：
#      function Invoke-XxxOp {
#        [CmdletBinding()]                 # <-- 这一行是关键，必须在 param 之前
#        param([string]$Op, [Alias('Args')][hashtable]$OpArgs)
#      }
#
# op 清单（模块归属是固定的，Node 侧按此拼 args）：
#   core : observe | screenshot | clipboard | window
#   input: mouse | key
#   uia  : ui_tree | ui_find | ui_act
#
# ── 坐标与 DPI ────────────────────────────────────────────────────────
# agent.ps1 启动时调用 [DshPc.Win32]::EnableDpiAwareness()（PMv2）。
# 因此：屏幕坐标、窗口矩形、UIA BoundingRectangle、SetCursorPos / SendInput
# 绝对坐标全都是**物理像素**，四者可以直接互相代入，不需要再缩放。
#
# ── ref（UI 元素引用）────────────────────────────────────────────────
# 形如 "<hwnd>/<i0>/<i1>/..."，hwnd 为 0 表示桌面根（AutomationElement.RootElement）。
# 例如 "1248/0/3/2"。解析时从 root 按索引逐层 FindAll(TreeScope.Children)，
# 任何一层越界或 expectName 不匹配都抛 E_STALE_REF，让模型重新枚举。
#
# ── op: observe ───────────────────────────────────────────────────────
# args: {}
# result: {
#   screen: { width, height, virtual:{x,y,width,height}, dpi, scale,
#             monitors:[{index,primary,rect:{x,y,width,height},dpi,scale}] },
#   cursor: { x, y },
#   foreground: <window>|null,
#   windows: [<window>],
#   env: { psVersion, pid, interactive, uia, sessionId, user }
# }
# <window> = { hwnd:number, title, class, pid, process, rect:{x,y,width,height},
#              minimized, maximized, focused, topmost }
#
# ── op: screenshot ────────────────────────────────────────────────────
# args: { target?:'screen'|'window'|'region', hwnd?, x?, y?, width?, height?,
#         path?, format?:'png'|'jpg', maxWidth?, quality? }
#   target 缺省 'screen'。'window' 需要 hwnd（或 title/pid）。'region' 需要 x/y/width/height。
# result: { path, width, height, bytes, source:{x,y,width,height}, scaled:boolean }
#
# ── op: clipboard ─────────────────────────────────────────────────────
# args: { action:'get'|'set'|'clear', text? }
# result: { action, text?, length? }
#
# ── op: window ────────────────────────────────────────────────────────
# args: { action, hwnd?, title?, pid?, x?, y?, width?, height?, timeoutMs?, intervalMs? }
#   action ∈ list | focus | minimize | maximize | restore | close | move | resize |
#            setbounds | wait | info
#   wait 额外 args: state ∈ exists | gone | foreground | title
# result: 单窗口动作 -> { window:<window> }；list -> { windows:[<window>] }；
#         wait -> { matched:boolean, elapsedMs, window:<window>|null }
#
# ── op: mouse ─────────────────────────────────────────────────────────
# args: { action:'move'|'click'|'doubleclick'|'rightclick'|'middleclick'|
#                  'down'|'up'|'drag'|'scroll'|'wheel'|'position',
#         x?, y?, ref?, button?:'left'|'right'|'middle', clicks?,
#         from?:{x,y}, to?:{x,y}, amount?, horizontal?:boolean,
#         durationMs?, stepDelayMs?, settleMs? }
#   x/y 与 ref 二选一；ref 取 UIA 元素矩形中心。
# result: { cursor:{x,y}, acted:{x,y}, button?, clicks? }
#
# ── op: key ───────────────────────────────────────────────────────────
# args: { action:'type'|'press'|'down'|'up', text?, keys?, intervalMs?, repeat?, settleMs? }
#   type : text 走 KEYEVENTF_UNICODE，中文/emoji 都能打。
#   press: keys 形如 "ctrl+shift+s" / "alt+tab" / "enter"，支持 "ctrl+c,ctrl+v" 序列。
# result: { action, units?, combos?:[string] }
#
# ── op: ui_tree ───────────────────────────────────────────────────────
# args: { hwnd?, title?, pid?, depth?=6, maxNodes?=400, interactiveOnly?=false, includeOffscreen?=false }
#   selector 优先级：hwnd（0 = 桌面根 AutomationElement.RootElement）> title 子串 > pid。
#   只给 title/pid 时由 Select-PcWindow 解析；命中 0 个抛 E_NO_WINDOW，命中多个抛
#   E_AMBIGUOUS_WINDOW（要求改用 hwnd）——**不会**静默回退到前台窗口。
#   一个 selector 都不给时：用**前台窗口**，前台窗口取不到才退桌面根。
# result: { root:<node>|null, nodes:[<node>], truncated:boolean, scanned:number }
#
# ── op: ui_find ───────────────────────────────────────────────────────
# args: { hwnd?, title?, pid?, name?, automationId?, type?, className?, regex?,
#         maxResults?=25, interactiveOnly?=true }
#   selector 语义与 ui_tree 完全一致（含"不给就取前台窗口"与"绝不静默回退"两条）。
# result: { matches:[<node>], truncated:boolean }
#
# ── op: ui_act ────────────────────────────────────────────────────────
# args: { ref, action:'invoke'|'click'|'setvalue'|'toggle'|'expand'|'collapse'|
#                     'focus'|'scrollintoview', value?, expectName? }
# result: { ref, action, verified?:boolean, value?:string }
#
# <node> = { ref, name, type, automationId, className,
#            rect:{x,y,width,height}, enabled, focusable, offscreen,
#            value?:string, patterns?:[string] }
#   type 是 ControlType 的短名（Button / Edit / Text / MenuItem / Pane ...）。
