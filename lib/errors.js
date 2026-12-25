/**
 * dsh-pc-control / lib/errors.js
 *
 * The PowerShell backend is ASCII-only and reports machine codes; this module
 * turns them into the Chinese sentence the model actually reads. Anything
 * unmapped falls back to the backend's own English detail, so a new backend
 * code never becomes a silent blank error.
 */

function listCandidates(details) {
  const candidates = details && Array.isArray(details.candidates) ? details.candidates : []
  if (candidates.length === 0) return ''
  const items = candidates
    .slice(0, 8)
    .map((item) => `hwnd=${item.hwnd}「${item.title || '(无标题)'}」`)
    .join('、')
  return `候选：${items}。请改用 hwnd 精确定位。`
}

const MESSAGES = {
  E_NO_WINDOW: (error) => {
    const details = error.details || {}
    if (details.title) return `没有标题含「${details.title}」的可见窗口。先用 pc_screen action=observe 查看当前有哪些窗口。`
    if (details.pid !== undefined) return `进程 pid=${details.pid} 没有可见窗口。`
    return '目标窗口不存在或已经关闭（hwnd 失效）。请重新枚举窗口。'
  },
  E_AMBIGUOUS_WINDOW: (error) => {
    const details = error.details || {}
    return `标题匹配到多个窗口，无法确定操作对象。${listCandidates(details)}`
  },
  E_STALE_REF: (error) => {
    const details = error.details || {}
    const ref = details.ref ? `（ref=${details.ref}）` : ''
    const expected = details.expected ? `，期望元素名「${details.expected}」` : ''
    return `元素引用已失效${ref}${expected}：界面已经变化。请重新用 pc_ui action=tree 或 action=find 获取新的 ref。`
  },
  E_NO_PATTERN: (error) => {
    const details = error.details || {}
    const patterns = Array.isArray(details.patterns) && details.patterns.length > 0
      ? `该元素只支持：${details.patterns.join('、')}。`
      : '该元素不暴露任何可编程操作能力。'
    return `这个元素不支持你要执行的动作。${patterns}可以改用 pc_mouse 点击它的矩形中心。`
  },
  E_BAD_ARGS: (error) => `参数不对：${error.message}`,
  E_TIMEOUT: () => '桌面操作超时，后端已重启。请缩小操作范围后重试（例如先聚焦窗口再操作单个元素）。',
  E_BACKEND_EXIT: () => 'pc-control 后端进程意外退出，已自动重启。请重试一次。',
  E_START_TIMEOUT: () => 'pc-control 后端启动超时。请检查 PowerShell 是否被安全软件拦截，或稍后重试。',
  E_SPAWN: () => '无法启动 PowerShell 后端。请确认系统里有 Windows PowerShell 5.1。',
  E_ABORTED: () => '操作已被取消。',
  E_DISPOSED: () => 'pc-control 后端已关闭（插件被卸载或 DSH 正在退出）。',
  E_WINDOW_MINIMIZED: () => '目标窗口已最小化，截不到画面。请先用 pc_window action=restore 恢复窗口。',
  E_NO_UIA: () => '这台机器的 UI Automation 不可用，控件树相关功能无法使用。仍可用 pc_screen 截图配合 pc_mouse 按坐标操作。',
  E_SCREENSHOT: (error) => `截图失败：${error.message}`,
  E_CLIPBOARD: (error) => `剪贴板操作失败：${error.message}`,
  E_NO_PROCESS: (error) => {
    const d = error.details || {}
    if (d.pid !== undefined) return `没有 pid=${d.pid} 的进程（可能已经退出）。用 pc_system action=processes 查看当前进程。`
    if (d.name) return `没有名为「${d.name}」的进程。用 pc_system action=processes 查看当前进程名。`
    return '目标进程不存在。'
  },
  E_RUN_FAILED: (error) => {
    const d = error.details || {}
    return `无法启动「${d.program || ''}」：${error.message}。请确认程序路径存在，或用 pc_system action=fileop op=search 先定位。`
  },
  E_NOT_FOUND: (error) => `路径不存在：${(error.details || {}).path || error.message}`,
  E_EXISTS: (error) => `目标已存在：${(error.details || {}).path || error.message}。要覆盖请传 overwrite=true。`,
  E_NO_AUDIO_API: () => '这台机器上无法加载音频控制接口，音量相关动作不可用（可用 pc_key 发音量媒体键代替）。',
  E_NO_DISPLAY_API: () => '显示器控制接口不可用，开关屏幕动作无法执行。',
  E_NO_BRIGHTNESS: (error) => `亮度控制不可用：${error.message}。外接显示器通常不支持 WMI 亮度，笔记本内屏才行。`,
  E_NOTIFY_FAILED: (error) => `通知投递失败：${error.message}`,
  E_NO_SERVICE: (error) => `没有名为「${(error.details || {}).name || ''}」的服务。用 pc_system action=service op=list filter=关键词 查一下。`,
  E_SERVICE_FAILED: (error) => {
    const d = error.details || {}
    const hint = d.hint ? `（${d.hint}）` : ''
    return `服务「${d.name || ''}」操作失败：${error.message}${hint}`
  },
  E_TASK_FAILED: (error) => `计划任务「${(error.details || {}).name || ''}」操作失败：${error.message}`,
  E_NO_REGISTRY: (error) => `注册表键不存在：${(error.details || {}).path || error.message}`,
  E_REGISTRY_FAILED: (error) => {
    const d = error.details || {}
    const hint = d.hint ? `（${d.hint}）` : ''
    return `注册表操作失败：${error.message}${hint}`
  },
  E_NETWORK: (error) => `网络信息读取失败：${error.message}`,
  E_FILEOP: (error) => `文件操作失败：${error.message}`,
  E_SHELL: (error) => `命令执行失败：${error.message}`,
  E_UNKNOWN_OP: (error) => `后端不认识这个操作：${error.message}`,
  E_INTERNAL: (error) => `后端内部错误：${error.message}`,
}

/**
 * Map a backend failure to the model-visible Chinese message.
 * @param {unknown} error
 * @returns {string}
 */
export function describeBackendError(error) {
  const code = error && error.code ? String(error.code) : ''
  const mapper = MESSAGES[code]
  if (mapper) return mapper(error)
  const detail = error && error.message ? String(error.message) : String(error)
  if (code) return `pc-control 操作失败（${code}）：${detail}`
  return `pc-control 操作失败：${detail}`
}

/**
 * Wrap a backend call so the model sees a Chinese explanation instead of a code.
 * @template T
 * @param {() => Promise<T>} run
 * @returns {Promise<T>}
 */
export async function withChineseError(run) {
  try {
    return await run()
  } catch (error) {
    if (error && error.code) throw new Error(describeBackendError(error))
    throw error
  }
}
