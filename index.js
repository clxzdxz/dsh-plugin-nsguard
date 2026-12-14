/**
 * dsh-plugin-nsguard
 *
 * 目的：应用往「此电脑 / 桌面 / 网络 / 控制面板」的 Explorer 命名空间里塞入口时，
 * 不锁用户、不蓝屏地把这些新增项撤掉（先 reg export 隔离，再删链接键，CLSID 不动）。
 *
 * 实现：注册 nsguard_* 工具；真正的守护逻辑在 Windows 常驻计划任务里跑
 * （%LOCALAPPDATA%\NsGuard\NsGuard.ps1，最高权限，登录自启），本文件只负责
 * 安装 / 卸载 / 查看 / 白名单。
 */
import { spawn } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const GUARD_HOME = path.join(process.env.LOCALAPPDATA || path.join(os.homedir(), 'AppData', 'Local'), 'NsGuard')
const ENGINE = path.join(GUARD_HOME, 'NsGuard.ps1')
const INSTALLER = path.join(HERE, 'guard', 'Install-NsGuard.ps1')
const UNINSTALLER = path.join(HERE, 'guard', 'Uninstall-NsGuard.ps1')

function text(body) { return [{ type: 'text', text: body }] }

function tempJsonPath() {
  return path.join(os.tmpdir(), `nsguard-${Date.now()}-${Math.random().toString(36).slice(2)}.json`)
}

function psFile(scriptPath, args, timeoutMs = 45000) {
  return new Promise((resolve) => {
    const child = spawn('powershell.exe', [
      '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
      '-WindowStyle', 'Hidden', '-File', scriptPath, ...args,
    ], { windowsHide: true })
    let out = ''
    let err = ''
    let done = false
    const timer = setTimeout(() => { try { child.kill() } catch { /* ignore */ } }, timeoutMs)
    const finish = (value) => { if (done) return; done = true; clearTimeout(timer); resolve(value) }
    child.stdout.on('data', (b) => { out += b.toString('utf8') })
    child.stderr.on('data', (b) => { err += b.toString('utf8') })
    child.on('error', (e) => finish({ exitCode: -1, out, err: String(e?.message || e) }))
    child.on('close', (code) => finish({ exitCode: code, out, err }))
  })
}

function asString(v, fallback = '') { return typeof v === 'string' ? v : fallback }
function asBool(v) { return v === true || v === 1 }
function asNumber(v, fallback = 0) { return typeof v === 'number' && Number.isFinite(v) ? v : fallback }
function normalizeEvent(e) {
  const src = e && typeof e === 'object' ? e : {}
  return {
    time: asString(src.time),
    ok: asBool(src.ok),
    hive: asString(src.hive),
    key: asString(src.key),
    name: asString(src.name),
    display: asString(src.display),
    target: asString(src.target),
    reason: asString(src.reason),
    error: asString(src.error),
  }
}
function normalizeItem(it) {
  const src = it && typeof it === 'object' ? it : {}
  return {
    id: asString(src.id),
    hive: asString(src.hive),
    key: asString(src.key),
    label: asString(src.label),
    name: asString(src.name),
    display: asString(src.display),
    target: asString(src.target),
    targetExists: asBool(src.targetExists),
    clsidExists: asBool(src.clsidExists),
    icon: asString(src.icon),
    verdict: asString(src.verdict),
  }
}
function normalizeParsed(value) {
  if (!value || typeof value !== 'object') return value
  const out = { ...value }
  if (out.task !== undefined && typeof out.task !== 'object') out.task = asString(out.task)
  if (out.task && typeof out.task === 'object') {
    out.task = {
      state: asString(out.task.state, 'unknown'),
      lastRunTime: asString(out.task.lastRunTime),
      lastTaskResult: asNumber(out.task.lastTaskResult, -1),
      nextRunTime: asString(out.task.nextRunTime),
    }
  }
  if (Array.isArray(out.items)) out.items = out.items.map(normalizeItem)
  if (Array.isArray(out.reverted)) out.reverted = out.reverted.map(normalizeEvent)
  if (Array.isArray(out.recentEvents)) out.recentEvents = out.recentEvents.map(normalizeEvent)
  if (out.whitelist !== undefined && !Array.isArray(out.whitelist)) out.whitelist = []
  if (out.count !== undefined) out.count = asNumber(out.count)
  if (out.baselineEntries !== undefined) out.baselineEntries = asNumber(out.baselineEntries)
  if (out.installed !== undefined) out.installed = asBool(out.installed)
  if (out.elevated !== undefined) out.elevated = asBool(out.elevated)
  if (out.guardProcessRunning !== undefined) out.guardProcessRunning = asBool(out.guardProcessRunning)
  if (out.enabled !== undefined) out.enabled = asBool(out.enabled)
  if (out.uninstalled !== undefined) out.uninstalled = asBool(out.uninstalled)
  if (out.ok !== undefined) out.ok = asBool(out.ok)
  if (out.guard !== undefined) out.guard = asString(out.guard)
  if (out.state !== undefined) out.state = asString(out.state)
  return out
}

async function runEngine(action, id) {
  if (!fs.existsSync(ENGINE)) {
    return { ok: false, error: 'NsGuard 尚未安装', hint: '先调用 nsguard_install' }
  }
  const jsonPath = tempJsonPath()
  const args = ['-Action', action, '-JsonPath', jsonPath]
  if (id) args.push('-Id', id)
  const r = await psFile(ENGINE, args)
  let parsed = null
  try { parsed = JSON.parse(fs.readFileSync(jsonPath, 'utf8')) } catch { /* ignore */ }
  try { fs.unlinkSync(jsonPath) } catch { /* ignore */ }
  if (!parsed) {
    return { ok: false, error: '守卫没有返回 JSON', exitCode: r.exitCode, stderr: (r.err || '').slice(0, 2000) }
  }
  return normalizeParsed(parsed)
}

async function runInstaller(scriptPath) {
  if (!fs.existsSync(scriptPath)) {
    return { ok: false, error: `安装脚本缺失：${scriptPath}` }
  }
  const jsonPath = tempJsonPath()
  const r = await psFile(scriptPath, ['-JsonPath', jsonPath], 120000)
  let parsed = null
  try { parsed = JSON.parse(fs.readFileSync(jsonPath, 'utf8')) } catch { /* ignore */ }
  try { fs.unlinkSync(jsonPath) } catch { /* ignore */ }
  if (!parsed) {
    return { ok: false, error: '安装脚本没有返回 JSON', exitCode: r.exitCode, stderr: (r.err || '').slice(0, 3000) }
  }
  return normalizeParsed(parsed)
}

function renderStatus(value) {
  if (!value || value.ok === false) return text(`NsGuard 调用失败：${value?.error ?? 'unknown'}`)
  const lines = []
  lines.push(`守卫安装：${value.installed ? '已安装' : '未安装'}${value.guardProcessRunning ? '，进程在跑' : '，进程未检测到'}`)
  const task = value.task
  if (task) {
    lines.push(`计划任务：${task.state ?? 'absent'}${task.lastTaskResult !== undefined ? `（上次结果 ${task.lastTaskResult}）` : ''}`)
  } else {
    lines.push('计划任务：不存在')
  }
  lines.push(`基线条目：${value.baselineEntries ?? 0}`)
  const wl = Array.isArray(value.whitelist) ? value.whitelist : []
  lines.push(`白名单：${wl.length ? wl.join(', ') : '（空）'}`)
  const events = Array.isArray(value.recentEvents) ? value.recentEvents : []
  if (events.length) {
    lines.push('最近动作：')
    for (const e of events.slice(-5)) {
      lines.push(`  ${e.time ?? ''} ${e.ok ? '撤掉' : '失败'} ${e.hive ? e.hive + '\\' : ''}${e.key ?? ''}\\${e.name ?? ''}${e.display ? `（${e.display}）` : ''}`)
    }
  }
  return text(lines.join('\n'))
}

function renderScan(value) {
  if (!value || value.ok === false) return text(`NsGuard 调用失败：${value?.error ?? 'unknown'}`)
  const items = Array.isArray(value.items) ? value.items : []
  if (!items.length) return text('这些命名空间位置当前是空的。')
  const order = { dead: 0, pending: 1, allowed: 2 }
  const sorted = items.slice().sort((a, b) => (order[a.verdict] ?? 9) - (order[b.verdict] ?? 9))
  const lines = [`共 ${items.length} 条；dead=目标已不存在，pending=新增未放行，allowed=基线/白名单。`]
  for (const it of sorted) {
    const target = it.target ? ` → ${it.target}${it.targetExists === false ? '（不存在）' : ''}` : ''
    const name = it.display ? `${it.display} ` : ''
    lines.push(`[${it.verdict}] ${name}${it.id}${target}`)
  }
  return text(lines.join('\n'))
}

function renderClean(value) {
  if (!value || value.ok === false) return text(`NsGuard 调用失败：${value?.error ?? 'unknown'}`)
  const list = Array.isArray(value.reverted) ? value.reverted : []
  if (!list.length) return text('没有发现目标已不存在的条目，无需清理。')
  const lines = [`已撤销 ${list.length} 条死链（删除前都已导出到隔离区）：`]
  for (const e of list) lines.push(`  ${e.ok ? 'OK' : 'FAIL'} ${e.id ?? `${e.hive}\\${e.key}\\${e.name}`}${e.error ? ` — ${e.error}` : ''}`)
  return text(lines.join('\n'))
}

function renderInstall(value) {
  if (!value || value.ok === false) {
    return text(`安装失败：${value?.error ?? 'unknown'}${value?.elevated === false ? '\n需要以管理员身份运行 DeepSeek Harness，或用管理员 PowerShell 执行 guard\\Install-NsGuard.ps1。' : ''}`)
  }
  return text(`NsGuard 已安装。\n计划任务状态：${value.task ?? 'unknown'}\n状态文件：${value.state ?? ''}\n新增的命名空间条目会在 1 秒内被隔离并撤销。`)
}

function toolDefinition(name, description, parameters, outputSchema, render, execute) {
  return {
    name,
    description,
    parameters,
    output: { schema: outputSchema, render },
    timeoutMs: 120000,
    async execute(args) { return execute(args ?? {}) },
  }
}

const TASK_SCHEMA = {
  type: 'object',
  properties: {
    state: { type: 'string' },
    lastRunTime: { type: 'string' },
    lastTaskResult: { type: 'number' },
    nextRunTime: { type: 'string' },
  },
  additionalProperties: true,
}
const EVENT_SCHEMA = {
  type: 'object',
  properties: {
    time: { type: 'string' },
    ok: { type: 'boolean' },
    hive: { type: 'string' },
    key: { type: 'string' },
    name: { type: 'string' },
    display: { type: 'string' },
    target: { type: 'string' },
    reason: { type: 'string' },
    error: { type: 'string' },
  },
  additionalProperties: true,
}
const STATUS_SCHEMA = {
  type: 'object',
  properties: {
    ok: { type: 'boolean' },
    error: { type: 'string' },
    installed: { type: 'boolean' },
    guardProcessRunning: { type: 'boolean' },
    enabled: { type: 'boolean' },
    baselineEntries: { type: 'number' },
    whitelist: { type: 'array', items: { type: 'string' } },
    task: TASK_SCHEMA,
    recentEvents: { type: 'array', items: EVENT_SCHEMA },
  },
  additionalProperties: true,
}
const SCAN_ITEM_SCHEMA = {
  type: 'object',
  properties: {
    id: { type: 'string' },
    hive: { type: 'string' },
    key: { type: 'string' },
    label: { type: 'string' },
    name: { type: 'string' },
    display: { type: 'string' },
    target: { type: 'string' },
    targetExists: { type: 'boolean' },
    clsidExists: { type: 'boolean' },
    icon: { type: 'string' },
    verdict: { type: 'string' },
  },
  additionalProperties: true,
}
const SCAN_SCHEMA = {
  type: 'object',
  properties: {
    ok: { type: 'boolean' },
    error: { type: 'string' },
    count: { type: 'number' },
    items: { type: 'array', items: SCAN_ITEM_SCHEMA },
  },
  additionalProperties: true,
}
const CLEAN_SCHEMA = {
  type: 'object',
  properties: {
    ok: { type: 'boolean' },
    error: { type: 'string' },
    count: { type: 'number' },
    reverted: { type: 'array', items: EVENT_SCHEMA },
  },
  additionalProperties: true,
}
const INSTALL_SCHEMA = {
  type: 'object',
  properties: {
    ok: { type: 'boolean' },
    error: { type: 'string' },
    installed: { type: 'boolean' },
    elevated: { type: 'boolean' },
    task: { type: 'string' },
    guard: { type: 'string' },
    state: { type: 'string' },
  },
  additionalProperties: true,
}
const UNINSTALL_SCHEMA = {
  type: 'object',
  properties: {
    ok: { type: 'boolean' },
    error: { type: 'string' },
    uninstalled: { type: 'boolean' },
  },
  additionalProperties: true,
}
const WHITELIST_SCHEMA = {
  type: 'object',
  properties: {
    ok: { type: 'boolean' },
    error: { type: 'string' },
    action: { type: 'string' },
    whitelist: { type: 'array', items: { type: 'string' } },
  },
  additionalProperties: true,
}

export const inject = ['tools']

export function apply(ctx, config = {}) {
  if (!ctx?.tools || typeof ctx.tools.register !== 'function') {
    ctx?.logger?.warn?.('dsh-plugin-nsguard: ctx.tools 不可用，工具未注册')
    return
  }
  const definitions = [
    toolDefinition(
      'nsguard_install',
      '安装/重装 NsGuard（Windows 注册表命名空间守卫）：给「此电脑 / 桌面 / 网络 / 控制面板」的 shell 命名空间'
        + '建立基线并注册登录自启的计划任务；此后任何应用新增的入口都会在约 1 秒内先导出隔离、再撤销，'
        + '已有系统条目不动，不锁用户权限。需要管理员权限（DSH 以管理员运行）。',
      { type: 'object', properties: {} },
      INSTALL_SCHEMA,
      renderInstall,
      () => runInstaller(INSTALLER),
    ),
    toolDefinition(
      'nsguard_uninstall',
      '卸载 NsGuard：停止并移除计划任务，删除守卫目录。不恢复已撤销的条目（隔离文件在删除前保留于 %LOCALAPPDATA%\\NsGuard\\quarantine，卸载会一并删）。',
      { type: 'object', properties: {} },
      UNINSTALL_SCHEMA,
      (value) => text(value?.ok ? 'NsGuard 已卸载。' : `卸载失败：${value?.error ?? 'unknown'}`),
      () => runInstaller(UNINSTALLER),
    ),
    toolDefinition(
      'nsguard_status',
      '查看 NsGuard 状态：是否安装、计划任务状态、守卫进程是否在跑、基线/白名单数量、最近几次撤销记录。'
        + '用户问「守卫在不在跑」「最近有没有东西被拦」时用。',
      { type: 'object', properties: {} },
      STATUS_SCHEMA,
      renderStatus,
      () => runEngine('status'),
    ),
    toolDefinition(
      'nsguard_scan',
      '列出当前「此电脑 / 桌面 / 网络 / 控制面板」命名空间里的所有入口，并标记 dead（目标已不存在）/ pending（新增、未放行）/ allowed（基线或白名单）。'
        + '用户问「还有没有残留」「这条是谁塞的」时用；只读。',
      { type: 'object', properties: {} },
      SCAN_SCHEMA,
      renderScan,
      () => runEngine('scan'),
    ),
    toolDefinition(
      'nsguard_clean_dead',
      '清理「死链」：只撤销目标路径已经不存在的命名空间入口（例如软件卸载后留下的空图标），'
        + '删除前会把注册表导出到隔离区；不动基线里的正常条目。confirm 必须为 true。',
      {
        type: 'object',
        properties: { confirm: { type: 'boolean', description: '必须为 true 才执行' } },
        required: ['confirm'],
      },
      CLEAN_SCHEMA,
      renderClean,
      async (args) => {
        if (args.confirm !== true) return { ok: false, error: '需要 confirm: true' }
        return runEngine('clean-dead')
      },
    ),
    toolDefinition(
      'nsguard_whitelist',
      '管理守卫白名单：add / remove / list。id 用 nsguard_scan 输出里的完整 id（如 HKCU:Software\\...\\{GUID}），'
        + '也可以只给 GUID。白名单里的条目不撤销。',
      {
        type: 'object',
        properties: {
          action: { type: 'string', enum: ['add', 'remove', 'list'], description: 'add / remove / list' },
          id: { type: 'string', description: '要放行或移除的完整 id 或 GUID；list 时忽略' },
        },
        required: ['action'],
      },
      WHITELIST_SCHEMA,
      (value) => {
        if (!value || value.ok === false) return text(`操作失败：${value?.error ?? 'unknown'}`)
        const wl = Array.isArray(value.whitelist) ? value.whitelist : []
        return text(`${value.action ? `${value.action} 完成。` : ''}当前白名单 ${wl.length} 条：${wl.length ? wl.join(', ') : '（空）'}`)
      },
      async (args) => {
        if (args.action === 'list') {
          const status = await runEngine('status')
          return { ok: status.ok, whitelist: status.whitelist ?? [] }
        }
        if (!args.id) return { ok: false, error: '缺少 id' }
        if (args.action !== 'add' && args.action !== 'remove') return { ok: false, error: 'action 只能是 add / remove / list' }
        return runEngine(args.action === 'add' ? 'whitelist-add' : 'whitelist-remove', args.id)
      },
    ),
  ]

  const disposers = []
  for (const def of definitions) {
    const originalRender = def.output.render
    const originalExecute = def.execute
    def.output = {
      schema: { type: 'object', properties: { text: { type: 'string' } }, required: ['text'] },
      render: (value) => text(typeof value?.text === 'string' ? value.text : ''),
    }
    def.execute = async (...args) => {
      try {
        const value = await originalExecute(...args)
        if (value && typeof value === 'object' && typeof value.text === 'string') return value
        const lines = originalRender(value)
        return { text: Array.isArray(lines) ? lines.map((entry) => entry?.text ?? '').join('\n') : String(lines) }
      } catch (error) {
        return { text: `调用失败：${error?.message ?? error}` }
      }
    }
    try {
      const dispose = ctx.tools.register(def)
      ctx?.logger?.info?.('dsh-plugin-nsguard: tool %s 已注册', def.name)
      if (typeof dispose === 'function') disposers.push(dispose)
    } catch (error) {
      ctx?.logger?.warn?.('dsh-plugin-nsguard: tool %s 未注册（%s）', def.name, error?.message ?? error)
    }
  }
  return () => { for (const d of disposers) { try { d() } catch { /* ignore */ } } }
}
