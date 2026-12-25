#!/usr/bin/env node
/**
 * dsh-pc-control / test/driver.mjs
 *
 * Directly drives backend/agent.ps1 through lib/backend.js, bypassing DSH.
 * Use it to debug a single op without spinning up the whole harness:
 *
 *   node test/driver.mjs observe
 *   node test/driver.mjs ui_tree '{"hwnd":1234,"depth":3}'
 *   node test/driver.mjs key '{"action":"type","text":"hello 中文"}'
 *   node test/driver.mjs --script        # print the ops this driver knows
 *
 * Exit code 0 means the op returned `ok: true`.
 */

import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

import { PcBackend } from '../lib/backend.js'

const here = dirname(fileURLToPath(import.meta.url))
const scriptPath = join(here, '..', 'backend', 'agent.ps1')

const OPS = [
  'ping',
  'observe',
  'screenshot',
  'clipboard',
  'window',
  'mouse',
  'key',
  'ui_tree',
  'ui_find',
  'ui_act',
]

const [, , rawOp, rawArgs] = process.argv

if (!rawOp || rawOp === '--help' || rawOp === '-h' || rawOp === '--script') {
  console.log('usage: node test/driver.mjs <op> [json-args]')
  console.log('ops  :', OPS.join(', '))
  process.exit(rawOp ? 0 : 2)
}

let args = {}
if (rawArgs && rawArgs.trim()) {
  try {
    args = JSON.parse(rawArgs)
  } catch (error) {
    console.error(`参数不是合法 JSON：${error.message}`)
    process.exit(2)
  }
}

const backend = new PcBackend({
  scriptPath,
  startupTimeoutMs: 30000,
  timeoutMs: 30000,
  log: (level, message) => console.error(`[${level}] ${message}`),
})

const started = Date.now()
try {
  if (rawOp === 'ping') {
    const info = await backend.start()
    console.log(JSON.stringify(info, null, 2))
  } else {
    const result = await backend.call(rawOp, args, { timeoutMs: 60000 })
    console.log(JSON.stringify(result, null, 2))
  }
  console.error(`\n[done] op=${rawOp} elapsed=${Date.now() - started}ms`)
  await backend.dispose()
  process.exit(0)
} catch (error) {
  console.error(`\n[failed] op=${rawOp} code=${error.code || '-'} message=${error.message}`)
  if (error.details && Object.keys(error.details).length > 0) {
    console.error(`details: ${JSON.stringify(error.details, null, 2)}`)
  }
  await backend.dispose()
  process.exit(1)
}
