# Task Status Overlay for Claude Code

A small, always-on-top Windows desktop logo that shows what Claude Code is doing—even while you are working in another application.

> **Windows only.** This is an independent, unofficial plugin and is not affiliated with or endorsed by Anthropic.

## Status display

| State | Appearance | Meaning |
| --- | --- | --- |
| Running | Orange, rotating logo | Claude Code is processing a task. |
| Idle | Gray, stationary logo | Nothing is running and no completion needs acknowledgement. |
| Completed | Green, brief bounce | The main turn answered successfully. Stays visible until clicked. |
| Needs input | Red, pulsing logo | Claude Code is waiting for permission, input, or another dialog action. |

With multiple sessions, the highest-priority state is shown in this order: **needs input → running → completed → idle**. Hover over the logo to see the project, state, and wait reason.

## Requirements

- Windows 10 or Windows 11
- Claude Code **2.1.335 or later**
- Windows PowerShell 5.1 or later and WPF (included with Windows)
- VS Code is optional; clicking the overlay focuses it when a running window is found

The plugin uses Claude Code's early-access function-hooks API. Future API changes may require a plugin update.

## Install

At a Claude Code terminal prompt:

```text
/plugin install task-status-overlay --marketplace zzy28-cloud/task-status-overlay
```

Or from a shell:

```bash
claude plugin install task-status-overlay --marketplace zzy28-cloud/task-status-overlay
```

Confirm the marketplace addition, then choose an installation scope. In the desktop app, click **+ → Plugins → Add marketplace**, enter `zzy28-cloud/task-status-overlay`, and then add the plugin.

## Use

The overlay starts automatically with a Claude Code session. Only one overlay process is created for sessions sharing the same plugin data directory.

- **Drag** the logo to move it; its position is saved.
- **Click** it to focus VS Code. A green completion is acknowledged and becomes idle.
- **Right-click** to focus VS Code, reset the position, or exit.
- After exiting, run **`/status-overlay`** in Claude Code to open it again.

A heartbeat is written every 10 seconds. Session state files without a heartbeat for 45 seconds are treated as stale and removed.

## Privacy and security

- No code, conversation content, or status data is sent to a network service.
- Local state contains only a session identifier, project folder name, task state, completion identifier, and timestamp.
- State is exchanged through local JSON files in the per-user `%LOCALAPPDATA%\ClaudeCodeStatusOverlay` directory.
- The launcher starts the included PowerShell scripts with **process-scoped `ExecutionPolicy Bypass`**. This does not change the machine, current-user, registry, or persistent PowerShell execution policy.
- Review `hooks/register.ts` and `scripts/*.ps1` before installation if you need to audit exactly what runs.

## Development and verification

```powershell
claude plugin validate .
claude plugin test .
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/status-overlay.ps1 -SelfTest
```

The test suite covers state transitions, completion acknowledgement, multi-session priority, logo geometry, and WPF control and animation construction.

## 中文简介

这是一个 Windows 桌面置顶浮窗：橙色表示运行中，灰色表示空闲，绿色表示已完成，红色表示需要人工确认或输入。绿色状态会一直保留到点击确认。浮窗支持拖动、记住位置、点击返回 VS Code，以及右键退出。

状态与对话内容不会上传到网络。浮窗仅在本地读取插件写入的状态文件。退出后可在 Claude Code 中输入 `/status-overlay` 重新打开。

## License

MIT. Claude and Anthropic names and logos belong to their respective owners; the license applies to this plugin's code and does not grant trademark rights.
