/**
 * dsh-pc-control / lib/tools.js
 *
 * The six model-facing tools. Everything deployment-specific (timeouts, allowed
 * actions, screenshot location) comes in from the plugin config so nothing here
 * hard-codes a tunable value.
 *
 * Design notes:
 * - One tool per input device / domain keeps the argument surface shallow; each
 *   tool's `action` discriminates the op the backend runs.
 * - `execute` returns the backend's canonical JSON untouched; all wording lives
 *   in lib/render.js so the renderer stays a pure function of (args, value).
 */

import { mkdirSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

import { defineTool } from '@deepseek-ai/dsh-tools'

import { withChineseError } from './errors.js'
import { formatSystem } from './render-system.js'
import {
  formatClipboard,
  formatKey,
  formatMouse,
  formatObserve,
  formatScreenshot,
  formatUiAct,
  formatUiFind,
  formatUiTree,
  formatWindow,
  textContent,
} from './render.js'

const MOUSE_ACTIONS = [
  'position',
  'move',
  'click',
  'doubleclick',
  'rightclick',
  'middleclick',
  'down',
  'up',
  'drag',
  'scroll',
]
const KEY_ACTIONS = ['type', 'press', 'down', 'up']
const WINDOW_ACTIONS = [
  'list',
  'info',
  'focus',
  'minimize',
  'maximize',
  'restore',
  'close',
  'move',
  'resize',
  'wait',
]
const UI_ACTIONS = ['tree', 'find', 'act']
const UI_OPERATIONS = [
  'invoke',
  'click',
  'setvalue',
  'toggle',
  'expand',
  'collapse',
  'focus',
  'scrollintoview',
]
const SCREEN_ACTIONS = ['observe', 'screenshot']

/**
 * `pc_system` actions. The first group takes an extra `op` sub-action; the rest
 * are self-contained. Keeping one flat action list keeps the model-facing
 * surface predictable.
 */
const SYSTEM_ACTIONS = [
  'info',
  'processes',
  'process',
  'run',
  'kill',
  'power',
  'volume',
  'brightness',
  'notify',
  'service',
  'task',
  'registry',
  'env',
  'network',
  'installed',
  'startup',
  'fileop',
  'shell',
  'audit',
]

/** Copy only the keys that carry a value, so the backend never sees `undefined`. */
function compact(source) {
  const out = {}
  for (const [key, value] of Object.entries(source)) {
    if (value === undefined || value === null || value === '') continue
    out[key] = value
  }
  return out
}

function assertOneOf(label, value, allowed) {
  if (!allowed.includes(value)) {
    throw new Error(`参数 ${label} 取值不合法：「${value}」。可选：${allowed.join('、')}`)
  }
}

function defaultScreenshotPath(config) {
  const dir = config.screenshotDir && config.screenshotDir.trim().length > 0
    ? config.screenshotDir
    : join(tmpdir(), 'dsh-pc-control')
  try {
    mkdirSync(dir, { recursive: true })
  } catch {
    /* the backend reports the real failure when it cannot write */
  }
  const stamp = new Date().toISOString().replace(/[:.]/g, '-')
  return join(dir, `shot-${stamp}.png`)
}

/**
 * @param {{ backend: import('./backend.js').PcBackend, config: Record<string, any> }} deps
 */
export function createPcTools(deps) {
  const { backend, config } = deps

  const callCore = (op, args, exec, timeoutMs) =>
    withChineseError(() => backend.call(op, args, { signal: exec.signal, timeoutMs }))

  const screenTool = defineTool({
    name: 'pc_screen',
    description:
      '看本机桌面。action=observe 返回屏幕尺寸/缩放、鼠标坐标、前台窗口和所有可见窗口列表；action=screenshot 把屏幕（或指定窗口/区域）截成图片文件并返回路径与尺寸。开始任何桌面操作前先用 observe 确认目标窗口和坐标系。截图文件可用 read_image 查看（需要模型具备视觉能力）。',
    parameters: {
      action: {
        type: 'string',
        required: true,
        enum: SCREEN_ACTIONS,
        description: 'observe=看桌面态势；screenshot=截图',
      },
      target: {
        type: 'string',
        enum: ['screen', 'window', 'region'],
        description: '截图范围：screen=整个屏幕（默认）；window=指定窗口；region=指定矩形区域',
      },
      hwnd: { type: 'number', description: '目标窗口句柄（target=window 时用，比 title 精确）' },
      title: { type: 'string', description: '目标窗口标题的子串（target=window 时可用）' },
      pid: { type: 'number', description: '目标进程 id（target=window 时可用）' },
      x: { type: 'integer', description: 'target=region 时区域左上角 x' },
      y: { type: 'integer', description: 'target=region 时区域左上角 y' },
      width: { type: 'integer', description: 'target=region 时区域宽度' },
      height: { type: 'integer', description: 'target=region 时区域高度' },
      path: { type: 'string', description: '截图保存的绝对路径（不填则自动放到临时目录）' },
      format: { type: 'string', enum: ['png', 'jpg'], description: '图片格式，默认 png' },
      maxWidth: { type: 'integer', description: '把图片等比缩小到该宽度（像素），用于省 token/带宽' },
      quality: { type: 'integer', description: 'jpg 质量 1-100，默认 80' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) =>
        textContent(args.action === 'screenshot' ? formatScreenshot(value || {}) : formatObserve(value || {})),
    },
    async execute(args, exec) {
      assertOneOf('action', args.action, SCREEN_ACTIONS)
      if (args.action === 'observe') {
        return await callCore('observe', {}, exec, config.timeoutMs)
      }
      const target = args.target || 'screen'
      const payload = compact({
        target,
        hwnd: args.hwnd,
        title: args.title,
        pid: args.pid,
        x: args.x,
        y: args.y,
        width: args.width,
        height: args.height,
        format: args.format,
        maxWidth: args.maxWidth,
        quality: args.quality,
        path: args.path || defaultScreenshotPath(config),
      })
      return await callCore('screenshot', payload, exec, config.screenshotTimeoutMs)
    },
  })

  const windowTool = defineTool({
    name: 'pc_window',
    description:
      '管理本机窗口。action：list=列所有可见窗口；info=看单个窗口状态；focus=激活到前台；minimize/maximize/restore=最小化/最大化/还原；close=发送关闭；move/resize=移动/改大小；wait=等窗口出现或变前台。目标用 hwnd（最精确）或 title 子串或 pid。操作窗口内控件前先 focus；等新窗口出现用 action=wait，不要反复 observe 轮询。',
    parameters: {
      action: {
        type: 'string',
        required: true,
        enum: WINDOW_ACTIONS,
        description: '要执行的动作',
      },
      hwnd: { type: 'number', description: '目标窗口句柄' },
      title: { type: 'string', description: '目标窗口标题的子串（模糊匹配，多个命中会报错要求改用 hwnd）' },
      pid: { type: 'number', description: '目标进程 id' },
      x: { type: 'integer', description: 'move/resize 时的左上角 x' },
      y: { type: 'integer', description: 'move/resize 时的左上角 y' },
      width: { type: 'integer', description: 'move/resize 时的宽度（像素）' },
      height: { type: 'integer', description: 'move/resize 时的高度（像素）' },
      state: {
        type: 'string',
        enum: ['exists', 'gone', 'foreground', 'title'],
        description: 'action=wait 时等待的期望状态，默认 exists',
      },
      timeoutMs: { type: 'integer', description: 'action=wait 的超时毫秒数，默认 8000' },
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => textContent(formatWindow(value || {})),
    },
    async execute(args, exec) {
      assertOneOf('action', args.action, WINDOW_ACTIONS)
      const payload = compact({
        action: args.action,
        hwnd: args.hwnd,
        title: args.title,
        pid: args.pid,
        x: args.x,
        y: args.y,
        width: args.width,
        height: args.height,
        state: args.state,
        timeoutMs: args.timeoutMs,
      })
      const timeoutMs = args.action === 'wait'
        ? Math.min(120000, Math.max(1000, (args.timeoutMs || config.waitTimeoutMs) + 4000))
        : config.timeoutMs
      return await callCore('window', payload, exec, timeoutMs)
    },
  })

  const mouseTool = defineTool({
    name: 'pc_mouse',
    description:
      '控制真实鼠标。action：position=查光标位置；move=移动；click/doubleclick/rightclick/middleclick=各种点击；down/up=按下/释放（可做长按与组合）；drag=拖拽；scroll=滚轮。坐标是屏幕物理像素、原点左上角。定位有三种：直接给 x,y；给 ref（pc_ui 里拿到的元素引用，后端自动用其中心）；drag 用 fromX/fromY 作起点、x/y 作终点。',
    parameters: {
      action: { type: 'string', required: true, enum: MOUSE_ACTIONS, description: '要执行的鼠标动作' },
      x: { type: 'integer', description: '目标 x（click/move/drag 终点等）' },
      y: { type: 'integer', description: '目标 y' },
      ref: { type: 'string', description: 'pc_ui 返回的元素引用，给了就用元素矩形中心作为坐标' },
      expectName: { type: 'string', description: '配合 ref 做一致性校验：元素名称不匹配就报错而不是乱点' },
      button: { type: 'string', enum: ['left', 'right', 'middle'], description: '键位，默认 left' },
      clicks: { type: 'integer', description: '点击次数，默认 1' },
      amount: { type: 'integer', description: 'scroll 的格数，正数向上/向左，默认 3' },
      horizontal: { type: 'boolean', description: 'scroll 是否水平滚动' },
      fromX: { type: 'integer', description: 'drag 起点 x（不填则用当前光标位置）' },
      fromY: { type: 'integer', description: 'drag 起点 y' },
      settleMs: { type: 'integer', description: '动作执行后额外等待的毫秒数，默认 0' },
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => textContent(formatMouse(value || {})),
    },
    async execute(args, exec) {
      assertOneOf('action', args.action, MOUSE_ACTIONS)
      const payload = compact({
        action: args.action,
        x: args.x,
        y: args.y,
        ref: args.ref,
        expectName: args.expectName,
        button: args.button || 'left',
        clicks: args.clicks,
        amount: args.amount,
        horizontal: args.horizontal,
        settleMs: args.settleMs,
      })
      if (args.action === 'drag' && (args.fromX !== undefined || args.fromY !== undefined)) {
        payload.from = { x: args.fromX ?? 0, y: args.fromY ?? 0 }
      }
      payload.action = args.action
      return await callCore('mouse', payload, exec, config.timeoutMs)
    },
  })

  const keyTool = defineTool({
    name: 'pc_key',
    description:
      '控制真实键盘。action=type 输入文本（支持中文与 emoji，走 Unicode 注入，不吃输入法）；action=press 发送键组合，如 "ctrl+s"、"alt+tab"、"enter"、"cmd"，多个用逗号分隔按顺序执行（"ctrl+a,ctrl+c"）；action=down/up 按住或释放。按键会送到当前前台窗口，先确认焦点在目标窗口上。',
    parameters: {
      action: { type: 'string', required: true, enum: KEY_ACTIONS, description: '要执行的键盘动作' },
      text: { type: 'string', description: 'action=type 时要输入的文本' },
      keys: { type: 'string', description: 'action=press/down/up 时的键，如 "ctrl+shift+s" 或 "ctrl+a,ctrl+c"' },
      intervalMs: { type: 'integer', description: 'type 时逐字符间隔毫秒数，默认 0（一次性提交）' },
      settleMs: { type: 'integer', description: '动作执行后额外等待的毫秒数，默认 0' },
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => textContent(formatKey(value || {})),
    },
    async execute(args, exec) {
      assertOneOf('action', args.action, KEY_ACTIONS)
      if (args.action === 'type' && (args.text === undefined || args.text === '')) {
        throw new Error('action=type 需要提供 text 参数')
      }
      if (args.action !== 'type' && !args.keys) {
        throw new Error(`action=${args.action} 需要提供 keys 参数，例如 "ctrl+s"`)
      }
      const payload = compact({
        action: args.action,
        text: args.text,
        keys: args.keys,
        intervalMs: args.intervalMs,
        settleMs: args.settleMs,
      })
      return await callCore('key', payload, exec, config.timeoutMs)
    },
  })

  const clipboardTool = defineTool({
    name: 'pc_clipboard',
    description:
      '读写本机剪贴板文本。action=get 读出当前文本；action=set 写入文本；action=clear 清空。适合在应用之间搬运长文本，或绕过输入法把一大段内容粘进输入框（set 之后用 pc_key 发 "ctrl+v"）。',
    parameters: {
      action: { type: 'string', required: true, enum: ['get', 'set', 'clear'], description: 'get / set / clear' },
      text: { type: 'string', description: 'action=set 时要写入的文本' },
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => textContent(formatClipboard(value || {})),
    },
    async execute(args, exec) {
      assertOneOf('action', args.action, ['get', 'set', 'clear'])
      if (args.action === 'set' && typeof args.text !== 'string') {
        throw new Error('action=set 需要提供 text 参数')
      }
      return await callCore('clipboard', compact({ action: args.action, text: args.text }), exec, config.timeoutMs)
    },
  })

  const uiTool = defineTool({
    name: 'pc_ui',
    description:
      '通过 Windows UI Automation 按控件语义操作界面（比坐标点更可靠，优先用它）。action=tree 枚举目标窗口的控件树，每个节点给出 ref、控件类型、名称、矩形、可用能力；action=find 按名称/类型搜索控件；action=act 对某个 ref 执行 invoke（按按钮）、setvalue（填输入框）、toggle、expand、collapse、focus、scrollintoview。标准流程：tree 或 find 拿到 ref → act。ref 带 hwnd 前缀，界面变化后会失效，报 stale ref 就重新枚举。',
    parameters: {
      action: { type: 'string', required: true, enum: UI_ACTIONS, description: 'tree / find / act' },
      hwnd: { type: 'number', description: '目标窗口句柄；不给则用前台窗口' },
      title: { type: 'string', description: '目标窗口标题子串（hwnd 的替代）' },
      pid: { type: 'number', description: '目标进程 id' },
      depth: { type: 'integer', description: 'action=tree 的最大深度，默认 6' },
      maxNodes: { type: 'integer', description: 'action=tree 的节点上限，默认 400' },
      interactiveOnly: { type: 'boolean', description: '只保留可操作的控件（按钮、输入框、菜单项等）' },
      name: { type: 'string', description: 'action=find 时按名称子串搜索（不区分大小写）' },
      automationId: { type: 'string', description: 'action=find 时按 AutomationId 精确匹配' },
      type: { type: 'string', description: 'action=find 时按控件类型过滤，如 Button/Edit/MenuItem' },
      regex: { type: 'string', description: 'action=find 时用正则匹配名称' },
      maxResults: { type: 'integer', description: 'action=find 的返回上限，默认 25' },
      ref: { type: 'string', description: 'action=act 时要操作的元素引用' },
      operation: {
        type: 'string',
        enum: UI_OPERATIONS,
        description: 'action=act 时要执行的动作，默认 invoke',
      },
      expectName: { type: 'string', description: 'action=act 时校验元素名称，防止界面变化后点错' },
      value: { type: 'string', description: 'operation=setvalue 时要写入的文本' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => {
        const result = value || {}
        if (args.action === 'tree') return textContent(formatUiTree(result))
        if (args.action === 'find') return textContent(formatUiFind(result))
        return textContent(formatUiAct(result))
      },
    },
    async execute(args, exec) {
      assertOneOf('action', args.action, UI_ACTIONS)
      if (args.action === 'tree') {
        const payload = compact({
          hwnd: args.hwnd,
          title: args.title,
          pid: args.pid,
          depth: args.depth ?? config.maxDepth,
          maxNodes: Math.min(args.maxNodes ?? config.maxUiNodes, config.maxUiNodes),
          interactiveOnly: args.interactiveOnly,
        })
        return await callCore('ui_tree', payload, exec, config.uiTimeoutMs)
      }
      if (args.action === 'find') {
        const payload = compact({
          hwnd: args.hwnd,
          title: args.title,
          pid: args.pid,
          name: args.name,
          automationId: args.automationId,
          type: args.type,
          regex: args.regex,
          maxResults: args.maxResults,
          interactiveOnly: args.interactiveOnly,
        })
        if (!payload.name && !payload.automationId && !payload.type && !payload.regex) {
          throw new Error('action=find 至少要给 name / automationId / type / regex 中的一个条件')
        }
        return await callCore('ui_find', payload, exec, config.uiTimeoutMs)
      }
      if (!args.ref) throw new Error('action=act 需要提供 ref（先用 action=tree 或 find 获取）')
      const operation = args.operation || 'invoke'
      assertOneOf('operation', operation, UI_OPERATIONS)
      if (operation === 'setvalue' && typeof args.value !== 'string') {
        throw new Error('operation=setvalue 需要提供 value 参数')
      }
      const payload = compact({
        ref: args.ref,
        action: operation,
        expectName: args.expectName,
        value: args.value,
      })
      return await callCore('ui_act', payload, exec, config.uiTimeoutMs)
    },
  })

  const systemTool = defineTool({
    name: 'pc_system',
    description:
      '本机系统层总控 —— 桌面 GUI 之外的一切操作。action：' +
      'info=系统概览（CPU/内存/磁盘/显示器/是否管理员）；' +
      'processes=进程列表（name 过滤、limit、sortBy）；process=单进程详情（pid 或 name）；' +
      'run=启动程序或打开文件/网址（program、arguments、workDir、wait、elevated、hidden）；kill=结束进程（pid 或 name、force）；' +
      'power=电源（op=shutdown/restart/cancel/logoff/sleep/hibernate/lock/screenoff/screenon，delaySeconds）；' +
      'volume=音量（op=get/set/up/down/mute/unmute/toggle，level、step）；brightness=亮度（op=get/set，level，外接显示器通常不支持）；' +
      'notify=系统通知（title、message）；service=Windows 服务（op=list/start/stop/restart，name、filter，启停需管理员）；' +
      'task=计划任务（op=list/run/end/delete/enable/disable，name、filter）；' +
      'registry=注册表（op=get/set/delete，path 形如 HKCU\\Software\\X，name、value、type）；' +
      'env=环境变量（op=get/list/set/delete，name、value、scope=User/Machine/Process）；' +
      'network=网卡/IP/网关/已建立连接；installed=已安装程序（filter）；startup=开机启动项；' +
      'fileop=文件操作（op=list/search/props/mkdir/copy/move/rename/delete/open，path、destination、pattern、permanent）；' +
      'shell=执行 PowerShell 命令并拿回 stdout/stderr/退出码（command、timeoutMs、workDir）；' +
      'audit=操作台账（limit），查看本插件做过的写操作。' +
      '需要 op 的动作：power/volume/brightness/service/task/registry/env/fileop。所有破坏性写操作都会记入台账，默认删除文件进回收站。',
    parameters: {
      action: {
        type: 'string',
        required: true,
        enum: SYSTEM_ACTIONS,
        description: '要执行的动作（见工具描述）',
      },
      op: {
        type: 'string',
        description:
          '子动作。power: shutdown/restart/cancel/logoff/sleep/hibernate/lock/screenoff/screenon；' +
          'volume: get/set/up/down/mute/unmute/toggle；brightness: get/set；' +
          'service: list/start/stop/restart；task: list/run/end/delete/enable/disable；' +
          'registry: get/set/delete；env: get/list/set/delete；' +
          'fileop: list/search/props/mkdir/copy/move/rename/delete/open',
      },
      path: { type: 'string', description: '文件/目录路径，或注册表路径（支持 %ENV% 与 ~）' },
      name: { type: 'string', description: '进程名、服务名、任务名、注册表值名、环境变量名' },
      pid: { type: 'integer', description: '进程 id（process/kill 用）' },
      program: { type: 'string', description: 'action=run 要启动的程序、文件或网址' },
      arguments: { type: 'string', description: 'action=run 的命令行参数' },
      workDir: { type: 'string', description: 'action=run/shell 的工作目录' },
      wait: { type: 'boolean', description: 'action=run 是否等待进程结束（默认 false）' },
      elevated: { type: 'boolean', description: 'action=run 是否以管理员身份启动（会弹 UAC）' },
      hidden: { type: 'boolean', description: 'action=run 是否隐藏窗口' },
      force: { type: 'boolean', description: 'action=kill 是否强制结束（默认 true）' },
      mode: { type: 'string', description: 'action=power 的电源模式（也可用 op）' },
      delaySeconds: { type: 'integer', description: '关机/重启的延迟秒数，默认 10，可用 op=cancel 取消' },
      level: { type: 'integer', description: '音量或亮度百分比（0-100）' },
      step: { type: 'integer', description: '音量 up/down 的步长，默认 10' },
      title: { type: 'string', description: 'action=notify 的通知标题' },
      message: { type: 'string', description: 'action=notify 的通知正文' },
      filter: { type: 'string', description: 'service/task/installed 的名称过滤子串' },
      type: { type: 'string', description: 'action=registry op=set 的值类型：String/DWord/QWord/MultiString/ExpandString/Binary' },
      value: { type: 'string', description: 'action=registry/env 要写入的值' },
      scope: { type: 'string', enum: ['User', 'Machine', 'Process'], description: 'action=env 的作用域，默认 User' },
      pattern: { type: 'string', description: 'action=fileop op=search 的匹配模式，如 *.log' },
      maxResults: { type: 'integer', description: 'action=fileop op=search 的结果上限，默认 80' },
      destination: { type: 'string', description: 'action=fileop copy/move 的目标路径' },
      overwrite: { type: 'boolean', description: 'action=fileop copy/move 是否覆盖已存在的目标' },
      permanent: { type: 'boolean', description: 'action=fileop op=delete 是否永久删除（默认进回收站）' },
      newName: { type: 'string', description: 'action=fileop op=rename 的新文件名' },
      command: { type: 'string', description: 'action=shell 要执行的 PowerShell 命令' },
      timeoutMs: { type: 'integer', description: 'action=shell/run 的超时毫秒数' },
      limit: { type: 'integer', description: 'action=processes/audit 的返回条数上限' },
      sortBy: { type: 'string', enum: ['memory', 'name', 'pid'], description: 'action=processes 的排序方式，默认 memory' },
    },
    output: {
      schema: { type: 'json' },
      render: (args, value) => textContent(formatSystem(args.action, value || {})),
    },
    async execute(args, exec) {
      assertOneOf('action', args.action, SYSTEM_ACTIONS)
      const payload = compact({
        action: args.action,
        op: args.op,
        path: args.path,
        name: args.name,
        pid: args.pid,
        program: args.program,
        arguments: args.arguments,
        workDir: args.workDir,
        wait: args.wait,
        elevated: args.elevated,
        hidden: args.hidden,
        force: args.force,
        mode: args.mode || (args.action === 'power' ? args.op : undefined),
        delaySeconds: args.delaySeconds,
        level: args.level,
        step: args.step,
        title: args.title,
        message: args.message,
        filter: args.filter,
        type: args.type,
        value: args.value,
        scope: args.scope,
        pattern: args.pattern,
        maxResults: args.maxResults,
        destination: args.destination,
        overwrite: args.overwrite,
        permanent: args.permanent,
        newName: args.newName,
        command: args.command,
        timeoutMs: args.timeoutMs,
        limit: args.limit,
        sortBy: args.sortBy,
      })
      // `power` reads `mode`; the shared `op` key stays for the other sub-actions.
      if (args.action === 'power' && !payload.mode) payload.mode = args.op

      let timeoutMs = config.systemTimeoutMs
      if (args.action === 'shell') {
        timeoutMs = Math.min(600000, Math.max(5000, (args.timeoutMs || 30000) + 8000))
      } else if (args.action === 'run' && args.wait) {
        timeoutMs = Math.min(600000, Math.max(20000, (args.timeoutMs || 20000) + 10000))
      }
      return await callCore('system', payload, exec, timeoutMs)
    },
  })

  return [screenTool, windowTool, mouseTool, keyTool, clipboardTool, uiTool, systemTool]
}
