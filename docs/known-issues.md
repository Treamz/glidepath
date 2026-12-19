# Known issues

- **Echo cancellation can fail** on some audio setups (CoreAudio −10875). Glidepath then runs without
  it and holds the mic while Gemini speaks, so you can't talk over it with speakers; with headphones
  it works normally.
- **Gemini CLI** as the operator agent has not been run live yet (it needs a Google sign-in). Its
  lock-down settings and the names it gives Glidepath's tools in permission requests are untested.
- **Only the active display** is streamed; the model doesn't see other displays until the active
  window moves there.
- **Video frames are not redacted.** Secrets visible on screen reach the model as pixels.
- **`first_action_ms`** has not been measured against the brief's 400 ms target.
- **Ad-hoc builds** (no team in `Config/Local.xcconfig`) lose Screen Recording and Accessibility
  after every rebuild; macOS ties them to the signature.
- **⌃Space** as the shortcut collides with "Select the previous input source" on Macs with more
  than one keyboard layout; turn that off in System Settings → Keyboard → Shortcuts first.
- **Rich editors** (Notes, Google Docs, Slack) often don't expose their text through
  Accessibility, so `typed_text_visible` can be false after a successful paste or type.
