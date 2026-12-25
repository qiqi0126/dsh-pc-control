/**
 * dsh-pc-control / lib/render.js
 *
 * Turns canonical op results into the compact Chinese text the model reads.
 * All human-facing wording lives here (the PowerShell side is ASCII-only and
 * returns codes plus structure), so this file is the single place to change
 * when the tool voice needs to change.
 */

const MAX_TEXT_CHARS = 6000

function truncate(text, limit) {
  const max = limit || MAX_TEXT_CHARS
  if (text.length <= max) return text
  return `${text.slice(0, max)}\n……（已截断，共 ${text.length} 字符）`
}

function formatRect(rect) {
  if (!rect) return ''
  return `${rect.x},${rect.y} ${rect.width}×${rect.height}`
}

function describeWindowLine(win, index) {
  const parts = []
  if (typeof index === 'number') parts.push(`${index + 1}.`)
  parts.push(`hwnd=${win.hwnd}`)
  if (win.process) parts.push(`[${win.process}]`)
  parts.push(`「${win.title || '(无标题)' }」`)
  if (win.rect) parts.push(formatRect(win.rect))
  if (win.minimized) parts.push('已最小化')
  else if (win.maximized) parts.push('已最大化')
  if (win.focused) parts.push('← 前台')
  return parts.join(' ')
}

export function formatObserve(result) {
  const lines = []
  const screen = result.screen || {}
  const monitors = Array.isArray(screen.monitors) ? screen.monitors : []
  const scalePercent = Math.round((screen.scale || 1) * 100)
  lines.push(
    `屏幕：${screen.width}×${screen.height} 物理像素，${monitors.length} 块显示器，缩放 ${scalePercent}%（DPI ${screen.dpi}）`,
  )
  if (monitors.length > 1) {
    for (const monitor of monitors) {
      lines.push(
        `  · 显示器 ${monitor.index}${monitor.primary ? '（主）' : ''} ${formatRect(monitor.rect)} 缩放 ${Math.round((monitor.scale || 1) * 100)}%`,
      )
    }
  }
  const cursor = result.cursor || {}
  lines.push(`鼠标光标：(${cursor.x}, ${cursor.y})`)
  if (result.foreground) {
    lines.push(`前台窗口：${describeWindowLine(result.foreground)}`)
  } else {
    lines.push('前台窗口：无（桌面没有活动窗口）')
  }
  const windows = Array.isArray(result.windows) ? result.windows : []
  if (windows.length === 0) {
    lines.push('可见窗口：无')
  } else {
    lines.push(`可见窗口（${windows.length} 个，按 z 序，前台在最前）：`)
    windows.forEach((win, index) => lines.push(`  ${describeWindowLine(win, index)}`))
  }
  if (result.env && result.env.interactive === false) {
    lines.push('⚠ 当前会话不是交互式桌面（例如服务会话），鼠标键盘注入和截图可能无效。')
  }
  return truncate(lines.join('\n'))
}

export function formatScreenshot(result) {
  const lines = []
  const kb = Math.max(1, Math.round((result.bytes || 0) / 1024))
  lines.push(`已保存截图：${result.path}`)
  lines.push(`尺寸：${result.width}×${result.height}，${kb} KB${result.scaled ? '（已缩放）' : ''}，来源区域 ${formatRect(result.source)}`)
  lines.push('如需查看画面内容：具备视觉能力的模型可用 read_image 读取该文件；否则请用 pc_ui 读控件树来定位元素。')
  return truncate(lines.join('\n'))
}

export function formatWindow(result) {
  const lines = []
  if (Array.isArray(result.windows)) {
    if (result.windows.length === 0) return '当前没有可见窗口。'
    lines.push(`可见窗口（${result.windows.length} 个，按 z 序）：`)
    result.windows.forEach((win, index) => lines.push(`${describeWindowLine(win, index)}`))
    return truncate(lines.join('\n'))
  }
  if (typeof result.matched === 'boolean') {
    if (result.matched) {
      lines.push(`等待命中（耗时 ${result.elapsedMs}ms）。`)
      if (result.window) lines.push(describeWindowLine(result.window))
    } else {
      lines.push(`等待超时（${result.elapsedMs}ms），窗口状态没有变成期望值。`)
    }
    return truncate(lines.join('\n'))
  }
  if (result.window) {
    const win = result.window
    lines.push(`窗口状态：${describeWindowLine(win)}`)
    if (typeof result.activated === 'boolean') {
      lines.push(result.activated ? '已置于前台。' : '未能置于前台（可能被系统前台锁定策略拦截，或窗口不响应）。')
    }
    if (result.changed === false) lines.push('⚠ 后端报告这次调用没有产生实际变化。')
    return truncate(lines.join('\n'))
  }
  return truncate(JSON.stringify(result))
}

export function formatMouse(result) {
  const cursor = result.cursor || {}
  const acted = result.acted || cursor
  switch (result.action) {
    case 'position':
      return `鼠标光标在 (${cursor.x}, ${cursor.y})。`
    case 'move':
      return `鼠标已移动到 (${acted.x}, ${acted.y})。`
    case 'click':
      return `已在 (${acted.x}, ${acted.y}) 点击${result.clicks > 1 ? ` ${result.clicks} 次` : ''}（${result.button || 'left'} 键）。`
    case 'doubleclick':
      return `已在 (${acted.x}, ${acted.y}) 双击。`
    case 'rightclick':
      return `已在 (${acted.x}, ${acted.y}) 右键单击。`
    case 'middleclick':
      return `已在 (${acted.x}, ${acted.y}) 中键单击。`
    case 'drag':
      return `已从 (${(result.from || {}).x}, ${(result.from || {}).y}) 拖拽到 (${acted.x}, ${acted.y})。`
    case 'scroll':
      return `已在 (${acted.x}, ${acted.y}) 滚动 ${result.amount ?? 0} 格${result.horizontal ? '（水平）' : ''}。`
    case 'down':
      return `已在 (${acted.x}, ${acted.y}) 按下${result.button || 'left'}键（保持按下，需再调用 up）。`
    case 'up':
      return `已在 (${acted.x}, ${acted.y}) 释放${result.button || 'left'}键。`
    default:
      return `鼠标动作已执行：${JSON.stringify(result)}`
  }
}

export function formatKey(result) {
  if (result.action === 'type') {
    return `已输入 ${result.units ?? 0} 个字符。`
  }
  const combos = Array.isArray(result.combos) ? result.combos : []
  if (result.action === 'press') {
    return `已按下并释放：${combos.join('、') || '(未识别)'}。`
  }
  if (result.action === 'down') {
    return `已按住：${combos.join('、')}。`
  }
  if (result.action === 'up') {
    return `已释放：${combos.join('、')}。`
  }
  return `键盘动作已执行：${JSON.stringify(result)}`
}

export function formatClipboard(result) {
  if (result.action === 'get') {
    const text = result.text ?? ''
    if (text.length === 0) return '剪贴板当前是空的（或不含文本）。'
    return truncate(`剪贴板文本（${text.length} 字符）：\n${text}`)
  }
  if (result.action === 'set') {
    return `已写入剪贴板（${result.length ?? 0} 字符）${result.verified === false ? '，但回读校验不一致' : '，回读校验一致'}。`
  }
  return '已清空剪贴板。'
}

function formatNodeLine(node, depth) {
  const indent = '  '.repeat(depth)
  const type = node.type || 'Unknown'
  const name = node.name ? `「${node.name}」` : '(无名)'
  const parts = [`${indent}${type} ${name}`, `ref=${node.ref}`]
  if (node.rect && node.rect.width > 0 && node.rect.height > 0) parts.push(formatRect(node.rect))
  if (node.enabled === false) parts.push('已禁用')
  if (node.offscreen) parts.push('不可见')
  if (node.value) parts.push(`值=${JSON.stringify(node.value).slice(0, 80)}`)
  if (Array.isArray(node.patterns) && node.patterns.length > 0) parts.push(`能力=${node.patterns.join(',')}`)
  return parts.join(' ')
}

export function formatUiTree(result) {
  const nodes = Array.isArray(result.nodes) ? result.nodes : []
  if (nodes.length === 0) {
    return '没有枚举到任何 UI 元素。窗口可能是自绘界面（用 pc_screen 截图看）、或刚好在切换中，可稍后重试。'
  }
  const lines = []
  const truncated = result.truncated ? `，已截断（上限 ${nodes.length} 个）` : ''
  lines.push(`UI 元素树：${nodes.length} 个节点，扫描 ${result.scanned ?? nodes.length} 个${truncated}。`)
  const maxLines = 160
  let printed = 0
  for (const node of nodes) {
    if (printed >= maxLines) {
      lines.push(`……（还有 ${nodes.length - printed} 个节点未显示，可用 pc_ui action=find 缩小范围）`)
      break
    }
    const depth = typeof node.depth === 'number' ? node.depth : Math.max(0, String(node.ref || '').split('/').length - 1)
    lines.push(formatNodeLine(node, depth))
    printed += 1
  }
  lines.push('用法：把 ref 交给 pc_ui action=act（推荐 invoke/setvalue），或用 pc_mouse 配合 rect 中心点击。')
  return truncate(lines.join('\n'))
}

export function formatUiFind(result) {
  const matches = Array.isArray(result.matches) ? result.matches : []
  if (matches.length === 0) return '没有匹配到任何元素。可以放宽条件（只用 name 子串），或先用 pc_ui action=tree 看全树。'
  const lines = [`匹配到 ${matches.length} 个元素${result.truncated ? '（已达上限）' : ''}：`]
  for (const node of matches) lines.push(formatNodeLine(node, 0))
  return truncate(lines.join('\n'))
}

export function formatUiAct(result) {
  const parts = [`已对 ref=${result.ref} 执行 ${result.action}`]
  if (result.verified === true) parts.push('，回读校验通过')
  if (result.verified === false) parts.push('，但回读校验不一致')
  if (result.value !== undefined && result.value !== null) parts.push(`，当前值=${JSON.stringify(result.value)}`)
  return `${parts.join('')}。`
}

export function textContent(text) {
  return [{ type: 'text', text }]
}
