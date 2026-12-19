# Architecture

Glidepath is one native macOS app. There is no Glidepath server: the app talks straight to the
model provider the user picked, with the user's own key or plan. Everything that touches the
Mac (capture, input, accessibility, overlays, memory) runs inside the app.

```
                         ┌─────────────────────── Glidepath.app (Swift 6) ───────────────────────┐
 mic ── AVAudioEngine ───┤ AudioIO: 16 kHz PCM up, 24 kHz PCM down, voice processing (echo cancel) │
 screen ─ ScreenCaptureKit┤ ScreenStreamer: active display, ~1 FPS JPEG + a frame after each action │
                         │                                                                          │
                         │ Agent (orchestrator) ── picks the brain, Stop/epochs, steering, usage,   │
                         │        │                memory, metrics                                  │
                         │        ├─ LiveClient ───────────── WebSocket ── Gemini Live (voice+video)│
                         │        └─ ClaudeBrain (operator) ─ Claude API | Claude Code | OpenCode | │
                         │                                     Codex | Gemini CLI | Demo planner    │
                         │                 ▲ tools over MCP (127.0.0.1 + token, or stdio bridge)    │
                         │ ActionExecutor ─┴─ Guard (sensitive apps, forced confirms) ─ Redactor    │
                         │        ├─ InputDriver (CGEvent, tagged, release-all)                     │
                         │        ├─ UIElements (AX tree, press/set value/menu, web accessibility)  │
                         │        └─ Overlay + Mascot (click-through, every display)                │
                         │ TakeoverMonitor (user input wins; Esc Esc)  Memory (SQLite)  Log/Metrics │
                         └──────────────────────────────────────────────────────────────────────────┘
```

## Decisions

- **No server.** The brief's TypeScript server existed to hold model keys, quota and safety for a
  hosted product. Glidepath is bring-your-own-key, so a server would add a hop of latency and a
  place where screen frames pass through. Safety and the usage meter run in the app instead.
- **Two models, like the reference.** In Hybrid mode a full-duplex model (Gemini Live) holds the
  conversation and watches the screen; long tasks are delegated (`delegate_task`, non-blocking)
  to an operator agent that works through the accessibility tree, and its report comes back as
  the function response (`scheduling: WHEN_IDLE`), which Gemini then says.
- **Video at ~1 FPS JPEG, not H.264.** Gemini Live takes JPEG frames at up to 1 FPS; an H.264 track
  would only be decoded back into frames. Unchanged and blank frames are not sent.
- **Accessibility before pixels.** Named controls are pressed through AX (`press_element`,
  `set_value`, `secondary_action`), which can't miss. Coordinates are a fallback.
- **One executor for every brain.** Confirmations, Stop, user takeover, redaction and the
  sensitive-app rules apply the same way whichever model asked.
- **Agents locked down.** Each operator agent runs in its own empty folder with its built-in tools
  off or denied and sees only Glidepath's tools (see docs/threat-model.md).

## Coordinates

| Brain | Space | Meaning |
|---|---|---|
| Gemini Live | `normalized` | 0–1000 over the frame of the active display |
| Text agents | `screenshot` | pixels of a screenshot of the active display, scaled so its longest side is at most 1280 of the display's own pixels (not points) |

`ActionExecutor` converts both to global screen points. The active display is the one holding the
frontmost window; Gemini is told when it changes.

## Files

| Area | Files |
|---|---|
| Orchestration | `Sources/Agent/Agent.swift`, `ActionExecutor.swift`, `ToolSpec.swift`, `Guard.swift`, `Redactor.swift` |
| Gemini Live | `Sources/Gemini/LiveClient.swift` |
| Operator agents | `Sources/Claude/*` (API, Claude Code, ACP, Codex, Demo, MCP server, factory) |
| Capture and audio | `Sources/Media/*` |
| Input and AX | `Sources/Control/*` |
| UI | `Sources/UI/*` (HUD, overlay, mascot, settings) |
| Support | `Sources/Support/*` (settings, hotkey, log, metrics, usage meter, memory, MCP bridge) |
