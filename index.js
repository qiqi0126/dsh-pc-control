/**
 * dsh-pc-control — let the model drive the local Windows machine.
 *
 * Seven tools (`pc_screen`, `pc_window`, `pc_mouse`, `pc_key`, `pc_clipboard`,
 * `pc_ui`, `pc_system`) talk to one resident Windows PowerShell helper that owns
 * the Win32, UI Automation and system-management calls. See PROTOCOL.md for the
 * wire contract.
 *
 * The helper is started lazily on the first tool call and torn down with the
 * plugin, so loading DSH never leaves a stray console process behind.
 *
 * @module dsh-pc-control
 */

import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

import Schema from '@deepseek-ai/schemastery'

import { PcBackend } from './lib/backend.js'
import { createPcTools } from './lib/tools.js'

export const name = 'pc-control'

/** Only `tools` is required; every other service we touch is optional. */
export const inject = ['tools']

export const Config = Schema.object({
  enabled: Schema.boolean().default(true).description('是否启用本插件（关闭后 7 个 pc_ 工具全部不注册）'),
  confirmBeforeAction: Schema.boolean()
    .default(false)
    .description('每次调用 pc_ 工具前是否要求人工确认（多步自动化会很啰嗦，默认关闭）'),
  allowWindowClose: Schema.boolean()
    .default(true)
    .description('是否允许 pc_window action=close 关闭窗口'),
  allowPowerActions: Schema.boolean()
    .default(true)
    .description('是否允许 pc_system action=power（关机/重启/注销/睡眠/锁屏）；关掉后这些动作会被拒绝'),
  allowShell: Schema.boolean()
    .default(true)
    .description('是否允许 pc_system action=shell 执行任意 PowerShell 命令'),
  screenshotDir: Schema.string()
    .default('')
    .description('截图默认保存目录；留空则用系统临时目录下的 dsh-pc-control'),
  maxUiNodes: Schema.number().default(400).description('单次 pc_ui tree 的最大节点数（防爆）'),
  maxDepth: Schema.number().default(6).description('pc_ui tree 的默认最大深度'),
  timeoutMs: Schema.number().default(15000).description('普通桌面操作（键鼠/窗口/剪贴板）超时毫秒数'),
  screenshotTimeoutMs: Schema.number().default(30000).description('截图超时毫秒数'),
  uiTimeoutMs: Schema.number().default(25000).description('UI Automation 操作超时毫秒数'),
  systemTimeoutMs: Schema.number().default(45000).description('pc_system 系统动作（进程/服务/注册表/软件列表）超时毫秒数'),
  waitTimeoutMs: Schema.number().default(8000).description('pc_window action=wait 的默认等待毫秒数'),
  startupTimeoutMs: Schema.number().default(25000).description('后端 PowerShell 启动握手超时毫秒数'),
})

const here = dirname(fileURLToPath(import.meta.url))
const AGENT_SCRIPT = join(here, 'backend', 'agent.ps1')

function makeLogger(ctx) {
  try {
    const logger = typeof ctx.logger === 'function' ? ctx.logger('pc-control') : null
    if (!logger) return () => {}
    return (level, message) => {
      try {
        const fn = typeof logger[level] === 'function' ? logger[level] : logger.debug
        if (typeof fn === 'function') fn.call(logger, message)
      } catch {
        /* logging must never break a tool call */
      }
    }
  } catch {
    return () => {}
  }
}

/**
 * @param {import('@deepseek-ai/cordis').Context} ctx
 * @param {Record<string, any>} config
 */
export function apply(ctx, config) {
  const log = makeLogger(ctx)

  if (process.platform !== 'win32') {
    log('warn', `pc-control 只支持 Windows，当前平台是 ${process.platform}，已跳过注册`)
    return
  }

  const settings = config || {}
  if (settings.enabled === false) {
    log('info', 'pc-control 已被配置禁用，跳过注册')
    return
  }

  const resolved = {
    screenshotDir: settings.screenshotDir || '',
    maxUiNodes: settings.maxUiNodes ?? 400,
    maxDepth: settings.maxDepth ?? 6,
    timeoutMs: settings.timeoutMs ?? 15000,
    screenshotTimeoutMs: settings.screenshotTimeoutMs ?? 30000,
    uiTimeoutMs: settings.uiTimeoutMs ?? 25000,
    systemTimeoutMs: settings.systemTimeoutMs ?? 45000,
    waitTimeoutMs: settings.waitTimeoutMs ?? 8000,
    allowPowerActions: settings.allowPowerActions !== false,
    allowShell: settings.allowShell !== false,
  }

  const backend = new PcBackend({
    scriptPath: AGENT_SCRIPT,
    startupTimeoutMs: settings.startupTimeoutMs ?? 25000,
    timeoutMs: resolved.timeoutMs,
    log,
  })

  // Unregistering on unload: dispose the helper so no orphan PowerShell remains.
  ctx.effect(() => () => {
    backend.dispose().catch(() => {})
  })

  const tools = createPcTools({ backend, config: resolved })

  for (const tool of tools) {
    const guards = []
    if (tool.name === 'pc_window' && !resolved.allowWindowClose) {
      guards.push({ matches: (args) => args.action === 'close', message: '当前配置禁止关闭窗口（allowWindowClose=false）。如需关闭请让用户在配置里打开。' })
    }
    if (tool.name === 'pc_system') {
      if (!resolved.allowPowerActions) {
        guards.push({ matches: (args) => args.action === 'power', message: '当前配置禁止电源操作（allowPowerActions=false）。' })
      }
      if (!resolved.allowShell) {
        guards.push({ matches: (args) => args.action === 'shell', message: '当前配置禁止执行任意命令（allowShell=false）。' })
      }
    }
    ctx.tools.register(guards.length > 0 ? wrapToolGuards(tool, guards) : tool)
  }

  if (settings.confirmBeforeAction) {
    ctx.on('tools/pre-execute', async (exec, next) => {
      if (!exec || typeof exec.name !== 'string' || !exec.name.startsWith('pc_')) return next()
      return {
        kind: 'ask',
        reason: `pc-control 要执行 ${exec.name}，它会直接操作你的鼠标、键盘或窗口。`,
        displayReason: {
          en: `pc-control wants to run ${exec.name}, which drives your mouse, keyboard or windows directly.`,
          zh: `pc-control 要执行 ${exec.name}，它会直接操作你的鼠标、键盘或窗口。`,
        },
      }
    })
  }

  log('info', `pc-control 已注册 7 个工具（后端脚本 ${AGENT_SCRIPT}）`)
}

/**
 * Refuse specific actions at the tool layer when the deployment forbids them.
 * Wrapping the definition keeps the rest of the tool surface untouched.
 */
function wrapToolGuards(tool, guards) {
  return {
    ...tool,
    async execute(args, exec) {
      for (const guard of guards) {
        if (args && guard.matches(args)) {
          throw new Error(guard.message)
        }
      }
      return await tool.execute(args, exec)
    },
  }
}
