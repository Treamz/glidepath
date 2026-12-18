# Glidepath

Talk to your Mac and watch it work. An open-source, real-time computer-use agent for macOS,
built natively in Swift. Choose its brain:

| Mode | How it sees | How it hears and talks | Best for |
|---|---|---|---|
| **Gemini Live** | Live video of the screen, about 1 FPS | Gemini's own voice, and you can talk over it | Conversation, showing you where things are, apps without accessibility (canvases, games) |
| **Claude** | The frontmost window read as text through Accessibility, plus a screenshot when needed | Speech is transcribed on your Mac, and replies are read aloud | Precise, multi-step work in ordinary apps |
| **Hybrid** | Gemini watches and talks; it hands long tasks to Claude and tells you the result | Gemini | Both at once |

![The five built-in mascots in each mood: idle, listening, thinking, acting, speaking, error](docs/mascots.png)

An animated mascot lives in a corner of the screen. It flies to whatever the agent works on, shows what it hears and says in a speech bubble, and opens the controls when you click it. Pick a drop, cat, robot, ghost or owl in any colour, or use your own picture or GIF.

Claude is reached either through **your own Claude Code** (your Pro or Max plan, no API key) or with an **Anthropic API key**.

> Independent project. Not affiliated with OpenAI, Google or Anthropic.

## What it does

- **Voice or text.** Press <kbd>Control</kbd> + <kbd>Option</kbd> + <kbd>Space</kbd> and talk. It starts on the first step while you are still talking, and you can change course mid-task.
- **Shows or does.** Ask "where is dark mode?" and it points with a labelled ghost pointer or circles the switch. Say "turn it on" and it clicks it.
- **Precise clicks.** Both brains can read the frontmost app's Accessibility tree and click exact centres instead of guessing from pixels.
- **Your cursor stays yours.** After each click the pointer jumps back where you left it. Move the mouse or type and Glidepath waits until you stop.
- **Guardrails that don't trust the model.** Anything that sends, posts, buys or deletes gets a countdown in the HUD that you can cancel. Return in a terminal, ⌘Delete, ⌘Return and long-query URLs always get the countdown, whatever the model says. <kbd>Esc</kbd> twice, **Stop**, or saying "stop" ends the task. It never types passwords.
- **Claude Code runs locked down.** Its built-in tools (shell, files, web) are turned off. It only gets Glidepath's screen tools, served on 127.0.0.1 behind a token that is new on every launch.
- **Keys stay in the Keychain.** Audio, frames and text go straight from your Mac to the provider you chose, with no server in between.

## Requirements

- macOS 26 or later (on-device speech recognition)
- Xcode 26+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- At least one of:
  - a Gemini API key from [aistudio.google.com/apikey](https://aistudio.google.com/apikey), for the Gemini and Hybrid modes;
  - Claude Code installed and signed in, or an Anthropic API key, for the Claude and Hybrid modes.

## Build

```sh
cp Config/Local.example.xcconfig Config/Local.xcconfig   # put your Apple team ID in it
xcodegen generate
open Glidepath.xcodeproj                                 # then Run
```

Signing with a stable identity matters: macOS ties the Screen Recording and Accessibility
permissions to the app's signature, so an ad-hoc build loses them after every rebuild.

## First run

1. In Settings, choose a mode and paste the key it needs.
2. Allow **Screen Recording**, **Accessibility** (to click and type), **Microphone**, and, for Claude mode, **Speech Recognition**.
3. Press <kbd>⌃⌥Space</kbd> and say what you need.

| Control | What it does |
|---|---|
| <kbd>⌃⌥Space</kbd> | Open / minimise the bar (starts a session) |
| Stop, <kbd>Esc</kbd> twice, or say "stop" | Stop the current task, keep listening |
| Mic button | Mute, then type instead |
| × | End the session |

## How it works

```
                 ┌──────────── Gemini Live (WebSocket) ─────────────┐
mic 16 kHz ─────►│ voice + ~1 FPS JPEG frames in, voice + tool calls out │──┐
screen ─────────►└──────────────────────────────────────────────────┘  │ delegate_to_claude
                                                                       ▼ (hybrid)
mic ─► SpeechAnalyzer (on device) ─► text + window as text ─► Claude ─► tool calls
                                                   (Messages API, or Claude Code via local MCP)
                                                                       │
              ActionExecutor: overlay pointer and drawings, CGEvent clicks and keys,
              NSWorkspace, Accessibility, confirmations, Stop ◄────────┘
```

- `Sources/Gemini/LiveClient.swift`: the `BidiGenerateContent` socket, with context-window compression and session resumption.
- `Sources/Claude/ClaudeAPIBrain.swift`: streaming Messages API. Each tool starts the moment its block finishes streaming.
- `Sources/Claude/ClaudeCodeBrain.swift` + `MCPServer.swift`: a headless `claude -p` session speaking stream-json, with Glidepath's tools over MCP.
- `Sources/Agent/ToolSpec.swift`: the tools and prompts, written once and rendered for Gemini, Claude and MCP.
- `Sources/Agent/ActionExecutor.swift`: runs every tool, with confirmations, Stop and user takeover.
- `Sources/Agent/Agent.swift`: picks the brain and hands work between them.

Gemini uses coordinates normalized to 0–1000. Claude uses pixels of a screenshot whose longest side is 1280.

## Limits

- Main display only for now.
- Gemini sees about 1 FPS. Claude doesn't watch at all between steps; it reads the window again after acting.
- In Gemini modes the microphone streams the whole session, and Google bills for that. Mute it or end the session when you are done.

## License

MIT
