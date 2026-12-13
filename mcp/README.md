# MCP local desktop adapter

This stdio server is an optional bridge from an MCP host to the local Windows UIA driver. The deterministic task driver remains responsible for executing the task and reading back each verification state.

## Start

Use the PowerShell 7 executable and the absolute path to desktop_tree_mcp.ps1 in the MCP host's stdio server configuration. Do not start it under Windows PowerShell 5.1.

The server exposes two tools.

- inspect_window reads a bounded UI Automation subtree from a supplied live w-HWND. It reports the process id, element name, control type, automation id, class name, enabled/offscreen state, and whether the list was truncated. The returned observations can become stale immediately and can reveal on-screen private information. The tool does not move the pointer or change the window.
- run_verified_task accepts a task object with one to twenty steps and a 1–120000 ms budget. It returns the driver's report after reading the report file back. Every step requires one supported readback criterion. Supported operations are invoke, setvalue, click in post mode, wait, locate, dump, and get. It does not expose exec, cursor clicks, implicit via chains, or retries for mutating steps. File-existence, file-count, and log readbacks are confined to the current user's TEMP directory.

The host must request the user's approval before invoking a tool that accesses private window content or has side effects. run_verified_task is marked as potentially destructive and non-idempotent. The server does not claim that a tool call is safe because a model suggested it. A successful tool reply also does not replace the reported state verification.

For isolated acceptance tests, set DT_HAND_PIPE to a unique pipe name so the task driver cannot attach to or stop a user's default hand service. DT_METRICS_PATH can direct the minimal usage counter to an isolated JSONL file. By default it is stored under LocalAppData\desktop-tree-HolyMelody\mcp_usage.jsonl. Events contain outcome, step counts, and failure codes. They omit task text, window ids, element names, and values. The counter records MCP tool calls. It does not identify model vendors, billed usage, or human approvals.

## Protocol smoke

    pwsh -NoProfile -File bench\mcp_smoke.ps1 -Base "$env:TEMP\mcp-smoke-unique"

Use a new output directory for each run. The smoke owns and cleans up its WinForms target and isolated hand services. It exercises the 2025 handshake and current request metadata protocol path, then verifies returned state from the target's own log. It also drops one successful action reply to prove that the driver checks state and does not repeat the toggle.

Protocol interoperability has only been checked against the repository's stdio harness. Connect it to a real MCP host before relying on that host's approval behavior or schema handling.
