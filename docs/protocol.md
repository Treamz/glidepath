# Protocol

Glidepath has one tool vocabulary, defined once in `Sources/Agent/ToolSpec.swift` and rendered
three ways: Gemini function declarations, Claude Messages API tools, and MCP tools (for Claude
Code, OpenCode, Codex and Gemini CLI). Every call goes through `ActionExecutor`.

## Tools

| Tool | Changes the screen | Parameters |
|---|---|---|
| `point_at` | no | `x, y, label?` |
| `annotate` | no | `kind: circle\|box\|arrow\|note, x, y, width?, height?, from_x?, from_y?, text?` |
| `clear_annotations` | no | — |
| `press_element` | yes | `label, role?, index?, irreversible?, summary?` |
| `click` | yes | `x, y, button?, clicks?, label?, irreversible?, summary?` |
| `type_text` | yes | `text, irreversible?, summary?` |
| `paste` | yes | `text, irreversible?, summary?` |
| `set_value` | yes | `label, value, index?` |
| `secondary_action` | yes | `label` |
| `press_keys` | yes | `keys` (e.g. `cmd+shift+t`), `irreversible?, summary?` |
| `scroll` | yes | `x, y, direction, amount?` |
| `drag` | yes | `from_x, from_y, to_x, to_y, via?: [{x, y}]` |
| `hold` | yes | `x, y, milliseconds?, label?, irreversible?, summary?` |
| `hover` | yes | `x, y, label?` |
| `open_app` | yes | `name` |
| `open_url` | yes | `url` (http/https only) |
| `list_ui_elements` | no | `query?` |
| `screenshot` | no | — (text agents only) |
| `wait` | no | `seconds` |
| `remember` | no | `note` |
| `delegate_task` | — | `task` (Gemini, Hybrid only; non-blocking) |
| `cancel_delegated_task` | — | — (Gemini, Hybrid only) |

Coordinates are in the brain's space (see architecture.md).

## Results

Every result is a JSON object, passed through the redactor before any model sees it.

```json
{ "ok": true, "frontmost_app": "Mail",
  "focused": { "app": "Mail", "window": "New Message", "role": "TextArea", "value": "…" },
  "window_title_changed": true, "pressed": "Button \"Send\"" }
```

Errors: `{ "error": "Stopped by the user. Do not continue." }`, `"The user cancelled this action."`,
`"Missing x, y. Call click again with them."`, a blocked app's reason, and so on.
`list_ui_elements` returns `{ "frontmost_app", "count", "elements": [{ "role", "label", "x", "y" }] }`;
`screenshot` adds a JPEG image.

## Stop, cancellation and stale work

The orchestrator keeps an **epoch** that Stop bumps; every action captures the epoch it started in
and checks it between steps (typing, dragging, holding, waiting for a confirmation). Calls that
arrive after Stop are answered `Stopped by the user` until the user speaks or types again. Text
agents also carry a **run token**: a cancelled run's late tool calls are refused even if a new run
has started. This plays the role of the brief's stale-`frameId` check; Gemini Live gives no frame
reference to compare against (see parity.md).

## Transports

| Brain | Transport |
|---|---|
| Gemini Live | `wss://…BidiGenerateContent` — `setup`, `realtimeInput.{audio,video,text}`, `clientContent` (context, `turnComplete: false`), `toolResponse`; session resumption and context compression |
| Claude API | `POST /v1/messages` with `stream: true`; tools run as each `tool_use` block completes |
| Claude Code | `claude -p --input-format stream-json --output-format stream-json`, built-in tools off, MCP config in a 0600 file; one message in flight; `control_request: interrupt` |
| OpenCode | `opencode acp` (ACP v1): `initialize`, `session/new` with an HTTP MCP server and bearer header, `session/prompt`, `session/cancel`; permission requests answered by Glidepath |
| Gemini CLI | `gemini --acp`, MCP through `Glidepath --mcp-bridge` (stdio → local HTTP) |
| Codex | `codex exec --json … [resume <thread>] -` per message, prompt on stdin, SIGINT to stop |

## MCP server

`127.0.0.1`, random port, Streamable HTTP with JSON responses (`Connection: close`). Every request
needs `Authorization: Bearer <token>`, a fresh random token per launch. Methods: `initialize`,
`ping`, `tools/list`, `tools/call`; notifications get `202`.
