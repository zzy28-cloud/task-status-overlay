import { expect, mock, test } from 'claude-code/testing'

test('publishes running, waiting, completion, and idle transitions', async ($, on) => {
  const files = new Map<string, string>()
  const launches: unknown[] = []
  const statePath = 'D:\\local-app-data\\ClaudeCodeStatusOverlay\\claude-123.json'
  mock.clock(on)
  mock.env(on, { LOCALAPPDATA: 'D:/local-app-data' })

  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.id', () => ({ value: 'session-1' }))
  on('session.cwd', () => ({ value: 'D:/work/demo-project' }))
  on('session.info', () => ({
    value: { transcriptPath: '', state: { status: 'idle' as const } },
  }))
  on('session.state', (_, e) => ({ status: e.status }))
  on('turn.complete', (_, e) => ({ text: e.answer }))
  on('session.end', (_, e) => ({ sessionId: e.sessionId }))
  on('process.hookEnv', () => ({
    value: {
      CLAUDE_PID: '123',
      CLAUDE_PLUGIN_DATA: 'D:/plugin-data',
      CLAUDE_PLUGIN_ROOT: 'D:/plugin',
    },
  }))
  on('process.run', (_, e) => {
    launches.push(e.argv)
    return {
      value: {
        exitCode: 0,
        stdout: '',
        stderr: '',
        isStdoutTruncated: false,
        isStderrTruncated: false,
      },
    }
  })
  on('command.register', () => ({ value: { command: 'status-overlay' } }))
  on('fs.read', (_, e) => {
    const value = files.get(e.path)
    if (value === undefined) throw new Error('ENOENT')
    return { value }
  })
  on('fs.write', (_, e) => {
    files.set(e.path, e.text)
    return { value: undefined }
  })
  on('fs.rename', (_, e) => {
    const value = files.get(e.from)
    if (value === undefined) throw new Error('ENOENT')
    files.set(e.to, value)
    files.delete(e.from)
    return { value: undefined }
  })
  on('fs.remove', (_, e) => {
    files.delete(e.path)
    return { value: undefined }
  })

  const snapshot = () => {
    const text = files.get(statePath)
    expect(text).toBeDefined()
    return JSON.parse(text!)
  }

  await $.session.start({ cwd: 'D:/work/demo-project', surface: 'vscode', isInteractive: true })
  expect(launches.length).toBe(1)
  expect([...files.keys()]).toContain(statePath)
  expect(snapshot()).toEqual(expect.objectContaining({
    instanceId: 'claude-123',
    project: 'demo-project',
    state: 'idle',
    completionId: null,
  }))
  expect(launches.length).toBe(1)

  await $.session.state({ status: 'busy' })
  expect(snapshot().state).toBe('running')

  await $.session.state({ status: 'waiting', waitingFor: 'permission prompt' })
  expect(snapshot()).toEqual(expect.objectContaining({
    state: 'waiting',
    waitingFor: 'permission prompt',
  }))

  await $.session.state({ status: 'busy' })
  await $.turn.complete({
    answer: 'done', durationMs: 10, isAborted: false,
    turnId: 'turn-1', reason: 'answer',
  })
  await $.session.state({ status: 'idle' })
  expect(snapshot()).toEqual(expect.objectContaining({
    state: 'idle', completionId: 'turn-1',
  }))

  await $.turn.complete({
    answer: 'subagent done', durationMs: 5, isAborted: false,
    turnId: 'turn-subagent', reason: 'answer', agentId: 'agent-1',
  })
  expect(snapshot().completionId).toBe('turn-1')

  await $.session.state({ status: 'busy' })
  expect(snapshot().completionId).toBeNull()
  await $.turn.complete({
    answer: '', durationMs: 5, isAborted: true,
    turnId: 'turn-2', reason: 'aborted',
  })
  await $.session.state({ status: 'idle' })
  expect(snapshot()).toEqual(expect.objectContaining({
    state: 'idle', completionId: null,
  }))

  await $.session.end({ reason: 'other', sessionId: 'session-1', resume: { id: 'session-1' } })
  expect(files.has(statePath)).toBe(false)
})
