import type { EngineInterface, Register, SessionState } from 'claude-code'

type RawState = 'running' | 'waiting' | 'idle'

type Snapshot = {
  version: 1
  instanceId: string
  sessionId: string
  project: string
  state: RawState
  waitingFor: string | null
  completionId: string | null
  updatedAt: string
}

type Context = {
  instanceId: string
  sessionId: string
  project: string
  stateDir: string
  statePath: string
  tempPath: string
  launcherPath: string
  overlayPath: string
}

let contextPromise: Promise<Context> | undefined
let writeTail: Promise<void> = Promise.resolve()
let current: Pick<Snapshot, 'state' | 'waitingFor' | 'completionId'> = {
  state: 'idle',
  waitingFor: null,
  completionId: null,
}

function debug($: EngineInterface, text: string) {
  $.ui.log(`${$.plugin.name}: ${text}`, { to: 'debug' })
}

async function createContext($: EngineInterface): Promise<Context> {
  const [sessionId, cwd, env] = await Promise.all([
    $.session.id(),
    $.session.cwd(),
    $.process.hookEnv(),
  ])
  const localAppData = await $.env.get('LOCALAPPDATA')
  const userProfile = await $.env.get('USERPROFILE')
  const dataRoot = localAppData ??
    (userProfile ? `${userProfile}/.claude` : undefined) ??
    env.CLAUDE_PLUGIN_DATA

  if (!dataRoot) throw new Error('No local data directory is available.')

  // The state directory must not depend on the installation source. Inline,
  // marketplace, and updated copies all write to the same per-user location.
  const stateDir = `${dataRoot}/ClaudeCodeStatusOverlay`
  const identity = env.CLAUDE_PID || sessionId
  const instanceId = `claude-${identity.replace(/[^a-zA-Z0-9_.-]/g, '-')}`
  const project = cwd.split(/[\\/]/).filter(Boolean).pop() || cwd
  const root = env.CLAUDE_PLUGIN_ROOT || $.plugin.root

  return {
    instanceId,
    sessionId,
    project,
    stateDir,
    statePath: `${stateDir}/${instanceId}.json`,
    tempPath: `${stateDir}/${instanceId}.tmp`,
    launcherPath: `${root}/scripts/start-overlay.ps1`,
    overlayPath: `${root}/scripts/status-overlay.ps1`,
  }
}

function getContext($: EngineInterface) {
  if (!contextPromise) {
    const pending = createContext($)
    contextPromise = pending
    void pending.catch(() => {
      if (contextPromise === pending) contextPromise = undefined
    })
  }
  return contextPromise
}

function publish($: EngineInterface): Promise<void> {
  const task = writeTail.then(async () => {
    const context = await getContext($)
    const snapshot: Snapshot = {
      version: 1,
      instanceId: context.instanceId,
      sessionId: context.sessionId,
      project: context.project,
      state: current.state,
      waitingFor: current.waitingFor,
      completionId: current.completionId,
      updatedAt: new Date().toISOString(),
    }

    // Rename only after the whole JSON document is on disk. The overlay can
    // therefore poll frequently without ever having to parse a partial write.
    await $.fs.write(context.tempPath, JSON.stringify(snapshot))
    await $.fs.rename(context.tempPath, context.statePath)
  })

  writeTail = task.catch(error => {
    debug($, `status write failed: ${error instanceof Error ? error.message : String(error)}`)
  })
  return writeTail
}

function applySessionState(state: SessionState) {
  if (state.status === 'busy') {
    current = { state: 'running', waitingFor: null, completionId: null }
  } else if (state.status === 'waiting') {
    current = {
      state: 'waiting',
      waitingFor: state.waitingFor || 'input needed',
      completionId: null,
    }
  } else {
    // Keep completionId: the desktop overlay presents an unanswered completion
    // until the person clicks it, while the engine itself is already idle.
    current = { ...current, state: 'idle', waitingFor: null }
  }
}

async function restoreAndStart($: EngineInterface) {
  const context = await getContext($)
  let restored: Snapshot | undefined

  try {
    const candidate = JSON.parse(await $.fs.read(context.statePath)) as Snapshot
    if (candidate.version === 1 && candidate.sessionId === context.sessionId) {
      restored = candidate
    }
  } catch {
    // A first run has no state file. A malformed or stale file is replaced below.
  }

  if (restored) {
    current = {
      state: restored.state,
      waitingFor: restored.waitingFor,
      completionId: restored.completionId,
    }
  }

  const info = await $.session.info()
  if (info.state) applySessionState(info.state)
  await publish($)
}

async function launchOverlay($: EngineInterface) {
  const context = await getContext($)
  const result = await $.process.run([
    'powershell.exe',
    '-NoLogo',
    '-NoProfile',
    '-STA',
    '-ExecutionPolicy',
    'Bypass',
    '-WindowStyle',
    'Hidden',
    '-File',
    context.launcherPath,
    '-OverlayScript',
    context.overlayPath,
    '-StateDir',
    context.stateDir,
  ], { timeoutMs: 10_000 })

  if (result.exitCode !== 0) {
    throw new Error(result.stderr.trim() || `overlay launcher exited ${result.exitCode}`)
  }
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)

    try {
      await $.command.register({
        name: 'status-overlay',
        description: 'Open the Claude Code desktop status overlay',
      })
      await restoreAndStart($)
      await launchOverlay($)
      $.clock.every(10_000, async () => {
        await publish($)
      })
    } catch (error) {
      // Status reporting must never prevent the Claude Code session starting.
      debug($, `overlay start failed: ${error instanceof Error ? error.message : String(error)}`)
    }

    return started
  })

  on('session.state', async ($, e, next) => {
    applySessionState(e)
    await publish($)
    return next(e)
  })

  on('turn.complete', async ($, e, next) => {
    if (e.agentId === undefined) {
      current = {
        ...current,
        completionId: e.reason === 'answer' ? e.turnId : null,
      }
    }

    const completed = await next(e)
    if (e.agentId === undefined) await publish($)
    return completed
  })

  on('session.end', async ($, e, next) => {
    const ended = await next(e)

    try {
      const context = await getContext($)
      await writeTail
      if (e.reason === 'clear' || e.reason === 'resume') {
        current = { state: 'idle', waitingFor: null, completionId: null }
        await publish($)
      } else {
        await $.fs.remove(context.statePath).catch(() => undefined)
      }
    } catch (error) {
      debug($, `overlay cleanup failed: ${error instanceof Error ? error.message : String(error)}`)
    }

    return ended
  })

  on('command.run', { command: 'status-overlay' }, async $ => {
    try {
      await launchOverlay($)
      return { text: 'Claude Code 状态浮窗已启动。' }
    } catch (error) {
      return {
        text: `浮窗启动失败：${error instanceof Error ? error.message : String(error)}`,
      }
    }
  })
}
