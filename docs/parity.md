# Parity with the build brief

An honest checklist against `Glidepath-build-prompt.md` §2 and §8. **Done** means it is in the
code and builds; **live** marks what was also tried on a real Mac. Differences come with a reason.

## Functional parity (§2.1)

| # | Item | State |
|---|---|---|
| 1 | Voice, background listening counts toward the budget | Done (live: Gemini). Daily time budget counts connected time |
| 2 | Typing; ⌘D voice ↔ typing; mute | Done. ⌘D works while Glidepath is in front |
| 3 | Start on the first phrase | Done. Gemini Live is full-duplex; Agent mode sends each finished phrase at once |
| 4 | Steering: new words interrupt and redirect | Done. Gemini: native barge-in. Agents: cancel and resend with the old request as context |
| 5 | Continuous video, multi-display | Partly. ~1 FPS of the **active** display; Gemini is told when the display changes. No thumbnails of other displays yet |
| 6 | click/double click, drag with waypoints, scroll, type, keys, hold, release, open apps | Done |
| 7 | AX actions: press element, set value, secondary action | Done (`press_element` live in Chrome/Gmail) |
| 8 | Overlays: text, circles, arrows, notes, agent cursor, click-through, hidden from the model | Done, on every display; the cursor is the mascot or a ghost pointer |
| 9 | Pause before risky actions; Review | Done. Countdown; in mail and messengers an explicit Review with no countdown |
| 10 | Stop, Esc×2 in 1 s, configurable shortcut | Done. Default ⌃⌥Space: ⌃Space switches input sources on most Macs with two layouts; ⌃Space is selectable |
| 11 | Memory: SQLite history, permanent memory | Done (`remember` tool, Settings list, reset). No separate focus-journal ("Skysight") — see below |
| 12 | Usage: notices 10–40 % and 60–90 %, pause and ask at 50 % and 100 % | Done, local, per day. No credits |
| 13 | Privacy: nothing recorded; secrets masked before sending | Done for text (window text, tool results, history). Video frames can't be masked |
| 14 | Settings: action speed, shortcut, custom instructions (≤32 KB), memory reset | Done. "Model speed" is the provider's model choice |

## Architecture (§2.2, §5)

| Brief | Glidepath | Why |
|---|---|---|
| TS/Node server, WebRTC (LiveKit) | No server; WebSocket to Gemini Live; CLIs over stdio | BYO key: a server adds latency and a place frames pass through |
| GPT-Live + gpt-6-* delegation | Gemini Live + Claude/OpenCode/Codex/Gemini CLI/Claude API | The owner chose Gemini Live; the delegation contract is the same shape |
| H.264 video, keyframes | JPEG ≤1 FPS, dedup, blank-frame filter | What Gemini Live accepts |
| launchd helper + XPC service + unix socket JSON-RPC | All in the app process | One process keeps permissions in one place; nothing to install |
| `frameId` nonce on every command | Epochs and run tokens (see protocol.md) | Gemini Live has no frame reference to return |
| Separate safety model (probes → reviewer) | Deterministic client-side guard | Runs before every action with no extra model call; a model-based reviewer is a possible addition |
| Lock-screen guardian | Not done | Off by default in the brief; Glidepath stops on the lock screen instead |
| Skysight focus journal | Not done | Not needed for the task loop; would record activity the user didn't ask to keep |
| Opus audio, system-audio mixer | PCM to Gemini; no system audio | Gemini Live takes PCM |
| Multi-display composite with thumbnails | Active display only | Composite frames would change the coordinate space for the model |

## Deliverables (§8)

| Item | State |
|---|---|
| `make bootstrap && make run` | Done |
| Demo planner, three scenarios without keys | Done (`make demo N=1|2|3`, `scripts/run.sh --demo`) |
| docs: architecture, protocol, parity, sources, threat model, known issues | Done |
| Latency metrics in the log | Done: `capture_ms`, `first_action_ms`, `action_apply_ms` |
| Stale-command rejection | Done as epochs/run tokens |
| Tests | Unit tests for redaction, guard rules, key parsing, ACP permission matching, tool schemas, demo planner (`make test`) |
| `first_action_ms < 400` | Not measured on a real model yet |
