# Glidepath

Talk to your Mac and watch it work. An open-source, real-time computer-use agent for macOS,
built natively in Swift on the **Gemini Live API**.

Glidepath streams your voice and a live view of your screen to Gemini. The model answers out loud,
points at things, draws on the screen, and (when you ask it to) clicks, types and opens apps for you.

> Independent project. Not affiliated with OpenAI or Google.

## What it does

- **Voice or text.** Press <kbd>Control</kbd> + <kbd>Option</kbd> + <kbd>Space</kbd> and talk. It starts on the first step while you are still talking, and you can change course mid-task.
- **Sees your screen live.** About one frame a second, plus a fresh frame right after each action. Its own HUD and drawings are left out of the picture.
- **Shows or does.** Ask "where is dark mode?" and it points with a labelled ghost pointer or circles the switch. Say "turn it on" and it clicks it.
- **Precise clicks.** Before small targets it reads the frontmost app's Accessibility tree and clicks exact centres instead of guessing from video.
- **Your cursor stays yours.** After each click the pointer jumps back where you left it. Move the mouse or type and Glidepath waits until you stop.
- **Guardrails.** Anything that sends, posts, buys or deletes gets a countdown in the HUD that you can cancel. <kbd>Esc</kbd> twice or **Stop** ends the task at once. It never types passwords.
- **Bring your own key.** Your Gemini API key stays in the macOS Keychain. Audio and frames go straight from your Mac to Google, with no server in between.

## Requirements

- macOS 15 or later
- Xcode 16+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- A Gemini API key from [aistudio.google.com/apikey](https://aistudio.google.com/apikey)

## Build

```sh
xcodegen generate
open Glidepath.xcodeproj   # set your own signing team, then Run
```

Signing with a stable identity matters: macOS ties the Screen Recording and Accessibility
permissions to the app's signature, so an ad-hoc build loses them after every rebuild.

## First run

1. Paste your API key in Settings.
2. Allow **Screen Recording**, **Accessibility** (to click and type) and **Microphone**.
3. Press <kbd>⌃⌥Space</kbd> and say what you need.

| Control | What it does |
|---|---|
| <kbd>⌃⌥Space</kbd> | Open / minimise the bar (starts a session) |
| Stop, or <kbd>Esc</kbd> twice | Stop the current task, keep listening |
| Mic button | Mute, then type instead |
| × | End the session |

## How it works

```
mic ─► AVAudioEngine (voice processing, echo cancel) ─► 16 kHz PCM ─┐
screen ─► ScreenCaptureKit, ~1 FPS JPEG ────────────────────────────┼─► Gemini Live (WebSocket)
                                                                     │        │
speaker ◄─ 24 kHz PCM ◄──────────────────────────────────────────────┘        │ function calls
overlay (pointer, circles, arrows) ◄── Agent ◄──────────────────────────────────┘
CGEvent clicks / keys, NSWorkspace, Accessibility ◄──┘
```

- `Sources/Gemini/LiveClient.swift`: the `BidiGenerateContent` socket, with context-window compression (audio and video sessions otherwise end after 2 minutes) and session resumption across server resets.
- `Sources/Agent/ToolCatalog.swift`: the system prompt and the functions the model can call: `point_at`, `annotate`, `clear_annotations`, `click`, `type_text`, `press_keys`, `scroll`, `drag`, `open_app`, `open_url`, `list_ui_elements`, `wait`.
- `Sources/Agent/Agent.swift`: runs those calls in order, with confirmation, Stop and user-takeover handling.

Coordinates are normalized 0–1000 over the screen frame, the scale Gemini is trained on.

## Limits

- Main display only for now.
- Gemini takes video at about 1 FPS, so very fast-changing screens are seen with a delay.
- The microphone streams the whole time a session is open, and that is billed by Google. Mute it or end the session when you are done.

## License

MIT
