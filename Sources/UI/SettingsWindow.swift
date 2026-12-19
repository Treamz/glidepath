import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 820),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Glidepath Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(settings: .shared))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.level = .floating
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

private struct SettingsView: View {
    @ObservedObject var settings: Settings
    @State private var refresh = 0

    var body: some View {
        Form {
            Section("Mascot") {
                Toggle("Show a mascot on screen", isOn: $settings.mascotEnabled)
                if settings.mascotEnabled {
                    MascotPicker(settings: settings)
                    HStack {
                        ColorPicker("Colour", selection: $settings.mascotTint, supportsOpacity: false)
                            .disabled(settings.mascotCharacter == .custom)
                        Button("Reset") { settings.mascotTint = settings.mascotCharacter.defaultTint }
                            .disabled(settings.mascotCharacter == .custom)
                    }
                    Picker("Size", selection: $settings.mascotSize) {
                        ForEach(MascotSize.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Toggle("Flies to what it's working on", isOn: $settings.mascotFlies)
                    Toggle("Speech bubble", isOn: $settings.mascotBubble)
                    HStack {
                        Button("Use my own picture or GIF…") { chooseCustomImage() }
                        Button("Move home to the corner") { settings.mascotHomeX = -1; settings.mascotHomeY = -1 }
                    }
                    if let customError {
                        Text(customError).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            Section("Mode") {
                Picker("Brain", selection: $settings.mode) {
                    ForEach(BrainMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text("Applies to the next session.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Agent (for the Agent and Hybrid modes)") {
                Picker("Agent", selection: $settings.claudeTransport) {
                    ForEach(ClaudeTransport.allCases) { Text($0.title).tag($0) }
                }
                switch settings.claudeTransport {
                case .api:
                    SecureField("Anthropic API key", text: $settings.anthropicKey)
                    TextField("Model", text: $settings.claudeModel)
                case .claudeCode:
                    TextField("Model (sonnet, haiku, opus)", text: $settings.claudeCodeModel)
                    agentNote(found: ClaudeCodeBrain.findClaude() != nil, name: "Claude Code", signIn: "run `claude` once in Terminal")
                case .openCode:
                    TextField("Model (provider/model, blank = your OpenCode default)", text: $settings.openCodeModel)
                    agentNote(found: Operators.findOpenCode() != nil, name: "OpenCode", signIn: "run `opencode auth login` in Terminal")
                case .codex:
                    TextField("Model (blank = Codex default)", text: $settings.codexModel)
                    agentNote(found: CodexBrain.findCodex() != nil, name: "Codex", signIn: "run `codex login` in Terminal")
                case .demo:
                    Text("Runs short commands without any model, for trying Glidepath: “open Notes, new, type hello”, “show Format”, “scroll down”, “drag window right”.")
                        .font(.caption).foregroundStyle(.secondary)
                case .geminiCLI:
                    TextField("Model (blank = Gemini CLI default)", text: $settings.geminiCLIModel)
                    agentNote(found: Operators.findGeminiCLI() != nil, name: "Gemini CLI", signIn: "run `gemini` once in Terminal and sign in with Google")
                }
                Toggle("Read Claude's replies aloud", isOn: $settings.speakReplies)
                TextField("Speech language (blank = system, e.g. ru-RU)", text: $settings.speechLocale)
            }
            Section("Gemini") {
                SecureField("API key", text: $settings.apiKey)
                Text("Get one at aistudio.google.com/apikey. Stored in your Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Model", text: $settings.model)
                Picker("Voice", selection: $settings.voice) {
                    Section("Female") {
                        ForEach(GeminiVoices.all.filter(\.female)) { Text($0.label).tag($0.name) }
                    }
                    Section("Male") {
                        ForEach(GeminiVoices.all.filter { !$0.female }) { Text($0.label).tag($0.name) }
                    }
                }
                Text("Gemini Live only. Applies to the next session.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Behaviour") {
                Picker("Shortcut", selection: $settings.hotkey) {
                    ForEach(HotkeyChoice.allCases) { Text($0.title).tag($0) }
                }
                Picker("Action speed", selection: $settings.actionSpeed) {
                    ForEach(ActionSpeed.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Allow automating terminals (off: Glidepath tells you the command instead)", isOn: $settings.allowTerminals)
                Stepper(settings.usageBudgetMinutes == 0 ? "Daily time limit: none"
                        : "Daily time limit: \(settings.usageBudgetMinutes) min (asks at 50% and 100%)",
                        value: $settings.usageBudgetMinutes, in: 0...1440, step: 15)
                Stepper("Pause before sending or deleting: \(Int(settings.confirmSeconds)) s",
                        value: $settings.confirmSeconds, in: 1...10, step: 1)
                VStack(alignment: .leading) {
                    Text("Custom instructions")
                    TextEditor(text: $settings.customInstructions)
                        .font(.system(size: 12))
                        .frame(height: 80)
                }
            }
            MemorySection()
            Section("Permissions") {
                permissionRow("Screen Recording", granted: CGPreflightScreenCaptureAccess()) {
                    CGRequestScreenCaptureAccess()
                    open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                }
                permissionRow("Accessibility (click and type)", granted: AXIsProcessTrusted()) {
                    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    AXIsProcessTrustedWithOptions(options)
                    open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                }
                permissionRow("Microphone", granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in }
                }
                Button("Recheck") { refresh += 1 }
            }
            .id(refresh)
            Section {
                Text("Shortcut: Control + Option + Space opens Glidepath. Esc twice stops a task. Moving your mouse pauses it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 820)
    }

    @State private var customError: String?

    private func agentNote(found: Bool, name: String, signIn: String) -> some View {
        Text(found
             ? "Uses your signed-in \(name) (to sign in, \(signIn)). Its own tools are off; it only gets Glidepath's screen tools."
             : "\(name) is not installed.")
            .font(.caption).foregroundStyle(found ? Color.secondary : Color.red)
    }

    private func chooseCustomImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .gif, .heic, .webP, .tiff]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a square-ish picture or animated GIF for your mascot"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try settings.setCustomMascot(from: url)
            customError = nil
        } catch {
            customError = error.localizedDescription
        }
    }

    private func permissionRow(_ title: String, granted: Bool, request: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? .green : .secondary)
            Text(title)
            Spacer()
            if !granted { Button("Allow…", action: request) }
        }
    }

    private func open(_ url: String) {
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }
}

/// Permanent memory and recent history, both kept only on this Mac.
private struct MemorySection: View {
    @State private var notes: [Memory.Note] = []
    @State private var tasks: [Memory.TaskEntry] = []
    @State private var confirmReset = false

    var body: some View {
        Section("Memory (on this Mac only)") {
            if notes.isEmpty {
                Text("Nothing remembered yet. Say “remember that …” and the agent will keep it for every session.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(notes) { note in
                HStack {
                    Text(note.text).font(.system(size: 12))
                    Spacer()
                    Button { Memory.shared.forget(note.id); reload() } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                }
            }
            DisclosureGroup("Recent requests (\(tasks.count))") {
                ForEach(tasks) { task in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.request).font(.system(size: 12, weight: .medium)).lineLimit(2)
                        Text("\(task.status) · \(task.at.formatted(date: .abbreviated, time: .shortened))\(task.outcome.isEmpty ? "" : " · " + task.outcome)")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            Button("Reset memory and history…", role: .destructive) { confirmReset = true }
                .confirmationDialog("Delete everything Glidepath remembers and its history?", isPresented: $confirmReset) {
                    Button("Delete", role: .destructive) { Memory.shared.resetAll(); reload() }
                }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        notes = Memory.shared.notes()
        tasks = Memory.shared.recentTasks()
    }
}
