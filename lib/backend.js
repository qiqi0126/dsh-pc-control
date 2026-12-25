/**
 * dsh-pc-control / lib/backend.js
 *
 * Client for the resident PowerShell helper (`backend/agent.ps1`). One helper
 * process is shared by every tool call of one plugin instance; requests are
 * serialized because desktop automation is order-sensitive (a click must land
 * after the focus call that preceded it).
 *
 * The wire contract is frozen in PROTOCOL.md. This module owns exactly three
 * concerns: process lifecycle, newline-delimited JSON framing, and request
 * timeout / abort handling. Nothing here knows what the ops mean.
 */

import { spawn } from 'node:child_process'
import { existsSync } from 'node:fs'
import { join } from 'node:path'

/** Raised when the helper could not be started, died, or refused the request. */
export class BackendError extends Error {
  constructor(code, message, details) {
    super(message)
    this.name = 'BackendError'
    this.code = code
    this.details = details || {}
  }
}

/** Default per-op deadline. Screenshots are the only genuinely slow op. */
const DEFAULT_TIMEOUT_MS = 15000

function resolvePowershell() {
  const root = process.env.SystemRoot || process.env.windir || 'C:\\Windows'
  const candidate = join(root, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe')
  if (existsSync(candidate)) return candidate
  return 'powershell.exe'
}

export class PcBackend {
  /**
   * @param {object} options
   * @param {string} options.scriptPath absolute path to backend/agent.ps1
   * @param {number} [options.startupTimeoutMs]
   * @param {number} [options.timeoutMs] default per-request deadline
   * @param {(level: string, message: string) => void} [options.log]
   */
  constructor(options) {
    this.scriptPath = options.scriptPath
    this.startupTimeoutMs = options.startupTimeoutMs || 25000
    this.timeoutMs = options.timeoutMs || DEFAULT_TIMEOUT_MS
    this.log = options.log || (() => {})
    this.child = null
    this.ready = null
    this.startPromise = null
    this.pending = new Map()
    this.nextId = 1
    this.queue = Promise.resolve()
    this.disposed = false
    this.stderrTail = []
    this.info = null
  }

  /** True when a helper process is currently alive. */
  get alive() {
    return this.child !== null && this.child.exitCode === null && !this.child.killed
  }

  /** Start the helper (idempotent) and resolve with its ready payload. */
  async start() {
    if (this.disposed) throw new BackendError('E_DISPOSED', 'pc-control backend 已经关闭')
    if (this.alive && this.ready) return this.ready
    if (this.startPromise) return this.startPromise
    this.startPromise = this.#spawnHelper().finally(() => {
      this.startPromise = null
    })
    return this.startPromise
  }

  #spawnHelper() {
    return new Promise((resolve, reject) => {
      const exe = resolvePowershell()
      const args = [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        this.scriptPath,
      ]
      let child
      try {
        child = spawn(exe, args, { windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] })
      } catch (error) {
        reject(new BackendError('E_SPAWN', `无法启动 PowerShell：${error.message}`))
        return
      }

      this.child = child
      this.ready = null
      this.stderrTail = []

      let settled = false
      let buffer = ''
      const startTimer = setTimeout(() => {
        if (settled) return
        settled = true
        this.#killChild()
        reject(
          new BackendError(
            'E_START_TIMEOUT',
            `pc-control 后端在 ${this.startupTimeoutMs}ms 内没有就绪`,
            { stderr: this.stderrTail.join('\n') },
          ),
        )
      }, this.startupTimeoutMs)

      const failStart = (code, message) => {
        if (settled) return
        settled = true
        clearTimeout(startTimer)
        reject(new BackendError(code, message, { stderr: this.stderrTail.join('\n') }))
      }

      child.stdout.setEncoding('utf8')
      child.stdout.on('data', (chunk) => {
        buffer += chunk
        let index = buffer.indexOf('\n')
        while (index >= 0) {
          const line = buffer.slice(0, index).replace(/\r$/, '')
          buffer = buffer.slice(index + 1)
          this.#handleLine(line, { onReady: (info) => {
            if (settled) return
            settled = true
            clearTimeout(startTimer)
            this.ready = info
            this.info = info
            this.log('debug', `[pc-control] backend ready pid=${info.pid} ps=${info.psVersion}`)
            resolve(info)
          }, failStart })
          index = buffer.indexOf('\n')
        }
      })

      child.stderr.setEncoding('utf8')
      child.stderr.on('data', (chunk) => {
        const text = String(chunk)
        for (const line of text.split('\n')) {
          if (!line.trim()) continue
          this.stderrTail.push(line)
          if (this.stderrTail.length > 60) this.stderrTail.shift()
          this.log('debug', `[pc-control] ${line}`)
        }
      })

      child.on('error', (error) => {
        failStart('E_SPAWN', `PowerShell 进程错误：${error.message}`)
      })

      child.on('exit', (code, signal) => {
        const wasReady = this.ready !== null
        this.child = null
        this.ready = null
        clearTimeout(startTimer)
        if (!settled) {
          failStart('E_BACKEND_EXIT', `pc-control 后端启动即退出（code=${code} signal=${signal}）`)
        }
        const pending = [...this.pending.values()]
        this.pending.clear()
        for (const entry of pending) {
          clearTimeout(entry.timer)
          entry.reject(
            new BackendError('E_BACKEND_EXIT', 'pc-control 后端进程已退出，请重试本次操作', {
              stderr: this.stderrTail.join('\n'),
            }),
          )
        }
        if (wasReady && !this.disposed) {
          this.log('warn', `[pc-control] backend exited code=${code} signal=${signal}`)
        }
      })
    })
  }

  #handleLine(line, hooks) {
    if (!line || !line.trim()) return
    let message
    try {
      message = JSON.parse(line)
    } catch {
      this.log('warn', `[pc-control] 无法解析后端输出：${line.slice(0, 300)}`)
      return
    }
    if (message && message.ready === true) {
      hooks.onReady(message)
      return
    }
    const id = String(message.id ?? '')
    const entry = this.pending.get(id)
    if (!entry) {
      // dispose() sends the shutdown request without tracking a promise; its reply is expected.
      if (id === 'shutdown') return
      this.log('warn', `[pc-control] 收到未知 id 的响应：${id}`)
      return
    }
    this.pending.delete(id)
    clearTimeout(entry.timer)
    if (message.ok === true) {
      entry.resolve(message.result)
    } else {
      const error = message.error || {}
      entry.reject(new BackendError(error.code || 'E_UNKNOWN', error.message || '后端返回未知错误', error.details))
    }
  }

  /** Send one request; resolves with the op result or rejects with BackendError. */
  async call(op, args, options) {
    const opts = options || {}
    const run = async () => {
      const info = await this.start()
      const timeoutMs = opts.timeoutMs || this.timeoutMs
      const payload = {
        id: String(this.nextId++),
        op,
        args: args || {},
      }
      const signal = opts.signal
      if (signal && signal.aborted) {
        throw new BackendError('E_ABORTED', '操作已被取消')
      }
      return await new Promise((resolve, reject) => {
        const settle = (fn, value) => {
          const entry = this.pending.get(payload.id)
          if (!entry) return
          this.pending.delete(payload.id)
          clearTimeout(entry.timer)
          if (onAbort && signal) signal.removeEventListener('abort', onAbort)
          fn(value)
        }
        const timer = setTimeout(() => {
          this.log('warn', `[pc-control] op=${op} 超时 ${timeoutMs}ms，重启后端`)
          this.#killChild()
          settle(reject, new BackendError('E_TIMEOUT', `pc-control 操作超时（${timeoutMs}ms）：${op}`))
        }, timeoutMs)
        const onAbort = () => {
          this.log('debug', `[pc-control] op=${op} 被取消，重启后端`)
          this.#killChild()
          settle(reject, new BackendError('E_ABORTED', `pc-control 操作被取消：${op}`))
        }
        this.pending.set(payload.id, { resolve, reject, timer, abort: onAbort })
        if (signal) signal.addEventListener('abort', onAbort, { once: true })
        try {
          this.child.stdin.write(`${JSON.stringify(payload)}\n`, 'utf8')
        } catch (error) {
          settle(reject, new BackendError('E_WRITE', `写后端 stdin 失败：${error.message}`))
        }
        // Touch the handshake payload to keep the contract explicit.
        void info
      })
    }
    const chained = this.queue.then(run, run)
    // Keep the queue alive even when this request fails.
    this.queue = chained.then(
      () => undefined,
      () => undefined,
    )
    return chained
  }

  #killChild() {
    const child = this.child
    this.child = null
    this.ready = null
    if (!child) return
    try {
      child.kill()
    } catch {
      /* already gone */
    }
  }

  /** Stop the helper and reject anything in flight. */
  async dispose() {
    this.disposed = true
    const child = this.child
    if (child) {
      try {
        child.stdin.write(`${JSON.stringify({ id: 'shutdown', op: 'shutdown', args: {} })}\n`, 'utf8')
        child.stdin.end()
      } catch {
        /* ignore */
      }
      await new Promise((resolve) => {
        const timer = setTimeout(() => {
          this.#killChild()
          resolve()
        }, 1200)
        child.once('exit', () => {
          clearTimeout(timer)
          resolve()
        })
      })
    }
    this.#killChild()
    for (const entry of this.pending.values()) {
      clearTimeout(entry.timer)
      entry.reject(new BackendError('E_DISPOSED', 'pc-control 后端已关闭'))
    }
    this.pending.clear()
  }
}
