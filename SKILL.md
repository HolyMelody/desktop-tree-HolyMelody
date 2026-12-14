---
name: desktop-tree-holymelody
description: >
  Choose and reuse a suitable Windows automation channel to inspect desktop apps,
  operate controls, and verify results. Prefer direct app interfaces for tasks
  that do not require the GUI.
---

# Desktop-tree for Codex

Choose the quickest available channel that can do the task and confirm its result.
Reuse live processes, sessions and fresh profiles; use background operations when
supported. Visible input remains a fallback when the application requires it.

## Common entry points

Use PowerShell 7. Set $s to this installed Skill's scripts directory once per
session (use its actual path for a custom installation):

    $skillHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
    $s = Join-Path $skillHome 'skills\desktop-tree-HolyMelody\scripts'

Most tasks need only one of these entry points:

    # Read a GUI target. Use -Window instead of -App once its id is confirmed.
    & "$s\look.ps1" -App 'notepad.exe' -Match '设置' -Json
    # Check a direct interface without inspecting a GUI.
    & "$s\route.ps1" -Action excel -Json
    # Run independent file/text commands in one fastsh batch invocation.
    & "$s\fastsh.ps1" -Commands @('rg -n TODO src', 'fd -e md docs')

look returns the selected channel, target, actual items and observation status.
A completed observation can still contain no match; follow its next read-only
suggestion instead of treating ok as task completion. It resolves an app once and
keeps the same window through fallback. Multiple matches require an explicit
-Window. Supply -CdpPort only for an endpoint already matched to the target app;
look tries that semantic route first instead of scanning unrelated ports. Use
-Vision for a surface already known to lack useful controls.

## Select another channel only when needed

| Task or capability | Entry |
|---|---|
| Existing app CLI/API; Office COM | Use it directly; route -Action checks availability, not operation success. |
| Known Chromium/Electron endpoint | cdp.ps1 for DOM/AX; do not restart the user's app to create an endpoint. |
| Repeated native GUI steps | Reuse hand.ps1/handc; locate only the needed control. Use hand-batch.ps1 or a bounded drive.ps1 task with independent verify criteria. |
| Native controls without a useful UIA pattern | Supported Win32 messages in hand; the current MSAA/LegacyIAccessible path is unavailable. |
| Win32 app allowed to launch on a private desktop | offscreen.ps1 with handc, for semantic actions only; no coordinate input or general UWP support. |
| Self-drawn UI, icons or layout | see.ps1 for text, shot.ps1 for visual state; Computer Use is an optional input channel. |
| Existing Windows-MCP or another connected desktop MCP | Reuse exposed tools when they fit the task. For screenshots, skip UI tree extraction if supported. See the operator guide's external-backend section for target binding and input effects. |
| Existing pywinauto environment | Bind to the confirmed HWND; choose Win32 for supported native controls or UIA when needed. Reuse the Python session. |

When a known channel works, call it directly. Use route.ps1 for uncertain channel
selection, not before every action; -ProbeUia explicitly adds a bounded tree
probe. doctor.ps1 is for missing dependencies or diagnosis, not a task preflight.

## Result and recovery contract

Observe only enough to target the action, act once, then independently read back
a value, app status, file/log evidence or fresh screenshot. ok/delivered confirms
dispatch, not the requested state. Reacquire references after state changes and
tie coordinates to the current screenshot, bounds and DPI. Do not repeat an
uncertain toggle or submission. Keep existing destructive-action guards.

UIA defaults to one bounded attempt. A timeout, partial tree, complete empty tree,
window-selection failure and state-directory permission error are different
outcomes. Switch to a supported route rather than repeating whole-tree reads;
report remaining uncertainty and any visible-input fallback.

## Read details on demand

- [Operator guide](references/operator-guide.md): look result fields, channel
  commands, persistent sessions, drive tasks, elevation and MCP.
- [Fastsh guide](references/fastsh.md): batch execution and interpreter boundaries.
- [Electron reference](references/electron.md): thin trees and CDP prerequisites.
- [Product acceptance](docs/产品验收路线.md): supported scenarios and unresolved gates.
- [Measurement ledger](docs/方法谱系与代价测量.md) and
  [comparison](docs/跨方案同题实测.md): historical evidence, not current speed guarantees.

Agent-desktop observations and actions share %LOCALAPPDATA%\desktop-tree\agent-desktop
unless AGENT_DESKTOP_HOME overrides it. Use scripts/ad.ps1 for direct actions to
keep the same state root. Check state-root privacy separately from target access.
