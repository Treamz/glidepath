# Demo scenarios (no keys, no network)

The demo planner (`Sources/Claude/DemoBrain.swift`) turns short commands into Glidepath tool
calls without any model, so the whole loop — accessibility, input, overlays, confirmations, Stop —
can be tried first. Allow Screen Recording and Accessibility for Glidepath, then:

| Run | Scenario | What you should see |
|---|---|---|
| `make demo N=1` | `open Notes, new, type Hello from Glidepath` | Notes comes to the front, a new note opens, the mascot flies to it and the text is typed |
| `make demo N=2` | `open TextEdit, show Format` | TextEdit opens and an arrow labelled "Format" points at the Format menu |
| `make demo N=3` | `open Finder, scroll down, scroll up, drag window right, drag window left` | A Finder window scrolls, then is dragged right and back |

`scripts/run.sh --demo` runs all three in a row. Each step and its timing is in
`~/Library/Logs/Glidepath/glidepath.log` (`action_apply_ms`).

Try interrupting: move the mouse while a drag runs — the agent pauses, releases the button and
logs `user_interrupted`. Press Esc twice — the task stops.

You can also pick **Demo planner** as the agent in Settings and type your own commands:
`open <app>`, `new`, `type <text>`, `click <label>`, `show <label>`, `scroll up|down`,
`drag window left|right`, `wait`, `clear` (Russian works too: «открой Заметки, новая, напиши привет»).
