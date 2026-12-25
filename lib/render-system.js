/**
 * dsh-pc-control / lib/render-system.js
 *
 * Model-facing Chinese text for the `pc_system` tool. Kept separate from
 * render.js (which covers the six desktop tools) so the system surface can grow
 * without making the desktop renderers harder to read.
 *
 * Every function degrades gracefully on missing fields: the backend shape can
 * evolve and a renderer must never be the thing that breaks a tool call.
 */

const MAX_TEXT_CHARS = 6000

function truncate(text, limit) {
  const max = limit || MAX_TEXT_CHARS
  if (text.length <= max) return text
  return `${text.slice(0, max)}\n……（已截断，共 ${text.length} 字符）`
}

function list(lines, items, limit, render) {
  const max = limit || 40
  for (const item of items.slice(0, max)) lines.push(render(item))
  if (items.length > max) lines.push(`…… 还有 ${items.length - max} 项未显示（可用更精确的过滤条件）`)
}

function formatInfo(r) {
  const lines = []
  const admin = r.isAdmin ? '（管理员）' : '（普通用户，部分写操作需要提权）'
  lines.push(`主机：${r.hostname} / 用户 ${r.user}${r.domain && r.domain !== r.hostname ? ` @ ${r.domain}` : ''} ${admin}`)
  lines.push(`系统：${r.osCaption} ${r.osVersion}（Build ${r.osBuild}，${r.architecture}）`)
  lines.push(`CPU：${r.cpuName}，${r.cpuCores} 核 ${r.cpuLogical} 线程`)
  const memUsed = r.memoryUsedPct ?? 0
  lines.push(`内存：${r.memoryTotalGb} GB，已用 ${memUsed}%，剩余 ${r.memoryFreeGb} GB`)
  if (typeof r.uptimeMinutes === 'number') {
    const days = Math.floor(r.uptimeMinutes / 1440)
    const hours = Math.floor((r.uptimeMinutes % 1440) / 60)
    lines.push(`已开机：${days > 0 ? `${days} 天 ` : ''}${hours} 小时`)
  }
  const volumes = Array.isArray(r.volumes) ? r.volumes : []
  for (const v of volumes) {
    lines.push(`磁盘 ${v.drive} ${v.label ? `「${v.label}」` : ''}：剩余 ${v.freeText} / 共 ${v.totalText}`)
  }
  const screen = r.screen || {}
  if (screen.width) {
    const displays = Array.isArray(r.displays) ? r.displays.length : 0
    lines.push(`显示：${screen.width}×${screen.height}，${displays} 块显示器，缩放 ${Math.round((screen.scale || 1) * 100)}%`)
  }
  return lines.join('\n')
}

function formatProcesses(r) {
  const items = Array.isArray(r.processes) ? r.processes : []
  if (items.length === 0) return `没有匹配的进程${r.filter ? `（过滤：${r.filter}）` : ''}。`
  const lines = [`进程 ${r.total} 个，显示前 ${items.length} 个${r.truncated ? '（已截断）' : ''}，按 ${r.sortBy} 排序：`]
  list(lines, items, 60, (p) => {
    const parts = [`pid=${p.pid}`, `${p.name}`, p.memoryText]
    if (p.windowTitle) parts.push(`「${p.windowTitle}」`)
    return `  ${parts.join('  ')}`
  })
  return truncate(lines.join('\n'))
}

function formatProcessDetail(r) {
  const lines = [
    `进程 ${r.name}（pid=${r.pid}）`,
    `  内存：${r.memoryText}（峰值 ${r.peakText}），线程 ${r.threads}，句柄 ${r.handles}`,
  ]
  if (r.path) lines.push(`  路径：${r.path}`)
  if (r.commandLine) lines.push(`  命令行：${r.commandLine}`)
  if (r.startTime) lines.push(`  启动于：${r.startTime}`)
  if (r.responding === false) lines.push('  ⚠ 窗口无响应')
  if (Array.isArray(r.modules) && r.modules.length > 0) {
    lines.push(`  模块（前 ${r.modules.length} 个）：${r.modules.join('、')}`)
  }
  return lines.join('\n')
}

function formatRun(r) {
  if (r.waited && r.exited) {
    return `已运行「${r.program}」（pid=${r.pid}）并等待结束，退出码 ${r.exitCode}。`
  }
  if (r.timedOut) {
    return `已启动「${r.program}」（pid=${r.pid}），但等待 ${r.timeoutMs}ms 未结束，进程仍在运行。`
  }
  return `已启动「${r.program}」，pid=${r.pid}（未等待）。可用 pc_system action=process pid=${r.pid} 查看状态。`
}

function formatKill(r) {
  const killed = Array.isArray(r.killed) ? r.killed : []
  const failed = Array.isArray(r.failed) ? r.failed : []
  const lines = []
  if (killed.length > 0) {
    lines.push(`已结束 ${killed.length} 个进程：${killed.map((k) => `${k.name}(${k.pid})`).join('、')}`)
  }
  if (failed.length > 0) {
    lines.push(`失败 ${failed.length} 个：`)
    for (const f of failed) lines.push(`  ${f.name}(${f.pid})：${f.error}`)
  }
  if (lines.length === 0) return '没有进程被结束。'
  return lines.join('\n')
}

const POWER_TEXT = {
  shutdown: (r) => `已计划关机，${r.delaySeconds} 秒后执行。可用 pc_system action=power op=cancel 取消。`,
  restart: (r) => `已计划重启，${r.delaySeconds} 秒后执行。可用 pc_system action=power op=cancel 取消。`,
  cancel: () => '已取消计划中的关机/重启。',
  logoff: () => '已注销当前用户。DSH 会随之退出。',
  sleep: () => '已请求睡眠（若开启休眠则改为休眠）。',
  hibernate: () => '已请求休眠。',
  lock: () => '已锁定工作站。',
  screenoff: () => '已关闭显示器（不影响系统运行）。',
  screenon: () => '已唤醒显示器。',
}

function formatPower(r) {
  const fn = POWER_TEXT[r.mode]
  return fn ? fn(r) : `电源操作 ${r.mode} 已完成。`
}

function formatVolume(r) {
  const parts = []
  if (typeof r.level === 'number') {
    let text = `音量 ${r.level}%`
    if (typeof r.previous === 'number' && r.previous !== r.level) text += `（原 ${r.previous}%）`
    parts.push(text)
  }
  if (typeof r.muted === 'boolean') parts.push(r.muted ? '已静音' : '未静音')
  return parts.join('，') || '音量操作完成。'
}

function formatBrightness(r) {
  if (typeof r.level === 'number') {
    const extra = typeof r.applied === 'number' ? `，已应用到 ${r.applied} 块屏幕` : ''
    return `屏幕亮度 ${r.level}%${extra}。`
  }
  return '亮度操作完成。'
}

function formatNotify(r) {
  return `通知已投递（通道：${r.channel}）：${r.title}`
}

function formatService(r) {
  const items = Array.isArray(r.services) ? r.services : []
  if (items.length > 0 || r.total !== undefined && r.returned !== undefined) {
    if (items.length === 0) return '没有匹配的服务。'
    const lines = [`服务 ${r.total} 个，显示前 ${items.length} 个：`]
    list(lines, items, 60, (s) => `  ${s.name}  [${s.status}]  ${s.startType || ''}  ${s.displayName || ''}`)
    return truncate(lines.join('\n'))
  }
  return `服务 ${r.name} 执行 ${r.action} 完成，当前状态：${r.status}。`
}

function formatTask(r) {
  const items = Array.isArray(r.tasks) ? r.tasks : []
  if (items.length > 0 || (r.total !== undefined && r.returned !== undefined)) {
    if (items.length === 0) return '没有匹配的计划任务。'
    const lines = [`计划任务 ${r.total} 个，显示前 ${items.length} 个：`]
    list(lines, items, 60, (t) => `  ${t.name}  [${t.state}]  ${t.path || ''}`)
    return truncate(lines.join('\n'))
  }
  return `计划任务 ${r.name}：${r.action} 完成。`
}

function formatRegistry(r) {
  if (r.exists === false) return `注册表值不存在：${r.path} → ${r.name}`
  if (Array.isArray(r.values)) {
    const lines = [`注册表键 ${r.path}，共 ${r.count} 个值：`]
    list(lines, r.values, 60, (v) => `  ${v.name} = ${JSON.stringify(v.value)}`)
    return truncate(lines.join('\n'))
  }
  if (r.name !== undefined && r.value !== undefined) {
    return `${r.path}\n  ${r.name} = ${JSON.stringify(r.value)}`
  }
  if (r.written) return `已写入注册表：${r.path} → ${r.name}（${r.type}）`
  if (r.deleted) {
    return r.kind === 'key' ? `已删除注册表键：${r.path}` : `已删除注册表值：${r.path} → ${r.name}`
  }
  return JSON.stringify(r)
}

function formatEnv(r) {
  if (Array.isArray(r.variables)) {
    const lines = [`环境变量（作用域 ${r.scope}）共 ${r.count} 个：`]
    list(lines, r.variables, 60, (v) => `  ${v.name} = ${v.value}`)
    return truncate(lines.join('\n'))
  }
  if (r.exists === false) return `环境变量不存在：${r.name}（作用域 ${r.scope}）`
  if (r.value !== undefined) return `${r.name}（${r.scope}）= ${r.value}`
  if (r.written) return `已设置环境变量 ${r.name}（${r.scope}）。新开的进程才会看到新值。`
  if (r.deleted) return `已删除环境变量 ${r.name}（${r.scope}）。`
  return JSON.stringify(r)
}

function formatNetwork(r) {
  const lines = [`主机 ${r.hostname}`]
  const adapters = Array.isArray(r.adapters) ? r.adapters : []
  lines.push(`网卡 ${adapters.length} 个：`)
  for (const a of adapters) {
    lines.push(`  ${a.name} [${a.status}] ${a.linkSpeed || ''}`)
    for (const addr of a.addresses || []) {
      lines.push(`    ${addr.family} ${addr.address}/${addr.prefix}`)
    }
    if (a.gateways && a.gateways.length > 0) lines.push(`    网关 ${a.gateways.join('、')}`)
  }
  const conns = Array.isArray(r.connections) ? r.connections : []
  if (conns.length > 0) {
    lines.push(`已建立的连接（前 ${conns.length} 条）：`)
    for (const c of conns) lines.push(`  ${c.local} → ${c.remote}  ${c.process || ''}(${c.pid})`)
  }
  return truncate(lines.join('\n'))
}

function formatInstalled(r) {
  const apps = Array.isArray(r.applications) ? r.applications : []
  if (apps.length === 0) return `没有匹配的已安装程序${r.filter ? `（过滤：${r.filter}）` : ''}。`
  const lines = [`已安装程序 ${r.total} 个，显示前 ${apps.length} 个：`]
  list(lines, apps, 60, (a) => {
    const parts = [`  ${a.name}`]
    if (a.version) parts.push(`v${a.version}`)
    if (a.publisher) parts.push(`· ${a.publisher}`)
    if (a.sizeMb) parts.push(`· ${a.sizeMb} MB`)
    return parts.join(' ')
  })
  return truncate(lines.join('\n'))
}

function formatStartup(r) {
  const entries = Array.isArray(r.entries) ? r.entries : []
  if (entries.length === 0) return '没有发现开机启动项。'
  const lines = [`开机启动项 ${r.count} 个：`]
  for (const e of entries) {
    lines.push(`  ${e.name}  [${e.hive}]\n    ${e.command}`)
  }
  return truncate(lines.join('\n'))
}

function formatFileOp(r) {
  const action = r.action
  if (action === 'list') {
    const items = Array.isArray(r.items) ? r.items : []
    const lines = [`目录 ${r.path} 下 ${r.count} 项：`]
    for (const f of items) {
      lines.push(`  ${f.isFolder ? '[目录]' : '[文件]'} ${f.name}${f.sizeText ? `  ${f.sizeText}` : ''}`)
    }
    return truncate(lines.join('\n'))
  }
  if (action === 'search') {
    const results = Array.isArray(r.results) ? r.results : []
    if (results.length === 0) return `在 ${r.root} 下没有匹配「${r.pattern}」的文件。`
    const lines = [`在 ${r.root} 下匹配「${r.pattern}」的文件 ${results.length} 个：`]
    for (const f of results) lines.push(`  ${f.path}${f.sizeText ? `  ${f.sizeText}` : ''}`)
    return truncate(lines.join('\n'))
  }
  if (action === 'props') {
    return [
      `${r.path}`,
      `  ${r.isFolder ? '目录' : '文件'}，${r.sizeText || '0 B'}`,
      `  创建 ${r.created}  修改 ${r.modified}`,
      `  属性 ${r.attributes}${r.readOnly ? '（只读）' : ''}`,
    ].join('\n')
  }
  if (action === 'mkdir') return r.created ? `已创建目录：${r.path}` : `目录已存在：${r.path}`
  if (action === 'copy') return `已复制：${r.from} → ${r.to}`
  if (action === 'move') return `已移动：${r.from} → ${r.to}`
  if (action === 'rename') return `已重命名：${r.path} → ${r.newName}`
  if (action === 'delete') {
    if (!r.deleted) return `未删除（${r.reason || '不存在'}）：${r.path}`
    return r.permanent ? `已永久删除：${r.path}` : `已删除到回收站：${r.path}（可用资源管理器还原）`
  }
  if (action === 'open') return `已打开：${r.path}`
  return JSON.stringify(r)
}

function formatShell(r) {
  const lines = [`命令：${r.command}`, `退出码：${r.exitCode}`]
  if (r.stdout && r.stdout.trim()) lines.push(`stdout:\n${r.stdout.replace(/\s+$/, '')}`)
  if (r.stderr && r.stderr.trim()) lines.push(`stderr:\n${r.stderr.replace(/\s+$/, '')}`)
  if (!r.stdout || !r.stdout.trim()) lines.push('（stdout 为空）')
  if (r.truncated) lines.push('（输出已截断）')
  return truncate(lines.join('\n'))
}

function formatAudit(r) {
  const entries = Array.isArray(r.entries) ? r.entries : []
  if (entries.length === 0) return `操作台账为空：${r.path}`
  const lines = [`操作台账（最近 ${entries.length} 条，共 ${r.total} 条）：${r.path}`]
  for (const e of entries) {
    const detail = e.detail ? JSON.stringify(e.detail) : ''
    lines.push(`  ${e.ts || e.raw || ''}  ${e.action || ''}  ${e.outcome || ''}  ${detail}`)
  }
  return truncate(lines.join('\n'))
}

const FORMATTERS = {
  info: formatInfo,
  processes: formatProcesses,
  process: formatProcessDetail,
  run: formatRun,
  kill: formatKill,
  power: formatPower,
  volume: formatVolume,
  brightness: formatBrightness,
  notify: formatNotify,
  service: formatService,
  task: formatTask,
  registry: formatRegistry,
  env: formatEnv,
  network: formatNetwork,
  installed: formatInstalled,
  startup: formatStartup,
  fileop: formatFileOp,
  shell: formatShell,
  audit: formatAudit,
}

/** @param {string} action @param {Record<string, any>} result */
export function formatSystem(action, result) {
  const value = result || {}
  const formatter = FORMATTERS[action]
  if (!formatter) return JSON.stringify(value)
  try {
    return truncate(formatter(value))
  } catch (error) {
    return `渲染失败（${error.message}），原始结果：${JSON.stringify(value)}`
  }
}
