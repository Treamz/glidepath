# Glidepath 0.2.0

Talk to your Mac and watch it work. An open-source computer-use agent: it sees your screen, hears you, and clicks, types and opens apps for you.

## Install

1. Download `Glidepath-0.2.0.zip` below and unzip it.
2. Drag **Glidepath** to your Applications folder and open it.
3. The first time, macOS says it can't be opened because it is from an identified developer it hasn't seen. Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**, then open Glidepath again and confirm.
4. Allow **Screen Recording**, **Accessibility** and **Microphone** when asked (or from the buttons in Settings).
5. In Settings, pick a mode and add the key it needs. Press **⌃⌥Space** and talk.

The build is signed with an Apple Development certificate and notarized by Apple, so Gatekeeper knows it is unmodified. It is not a paid Developer ID build, which is why the first launch needs "Open Anyway".

## What it does

- **Three modes.** Gemini Live sees your screen as video and talks back, and you can talk over it. The Agent mode reads the frontmost window as text and is precise. Hybrid lets Gemini talk and hand long tasks to the agent.
- **Your own accounts, no new ones.** The agent can be Claude Code, OpenCode, Codex or Gemini CLI on the plan you already pay for, or Claude through an API key. Gemini Live needs a free Gemini API key.
- **A mascot.** Five animated characters (or your own picture or GIF), in any colour. It flies to whatever it is working on, shows what it hears and says, and opens the controls when you click it.
- **It shows or it does.** Ask where something is and it points. Tell it to do it and it clicks, types, scrolls, drags and opens apps. Named controls are pressed through Accessibility, so it doesn't miss.
- **You stay in charge.** Moving the mouse pauses it and it lets go of every key and button. Esc twice, Stop, or saying "stop" ends the task. Sending, deleting, buying and paying always ask first. Terminals and password prompts are off limits. Secrets in window text are masked before any model sees them.

## Build it yourself

```sh
make bootstrap && make run
```

See the [README](https://github.com/Treamz/glidepath#readme) for the full picture.
