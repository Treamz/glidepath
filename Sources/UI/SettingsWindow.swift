import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 760),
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
            Section("Claude") {
                Picker("Connect through", selection: $settings.claudeTransport) {
                    ForEach(ClaudeTransport.allCases) { Text($0.title).tag($0) }
                }
                if settings.claudeTransport == .api {
                    SecureField("Anthropic API key", text: $settings.anthropicKey)
                    TextField("Model", text: $settings.claudeModel)
                } else {
                    TextField("Model (sonnet, haiku, opus)", text: $settings.claudeCodeModel)
                    Text(ClaudeCodeBrain.findClaude() == nil
                         ? "Claude Code not found. Install it and sign in once in Terminal."
                         : "Uses your signed-in Claude Code. Built-in tools are off; it only gets Glidepath's screen tools.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Read Claude's replies aloud", isOn: $settings.speakReplies)
                TextField("Speech language (blank = system, e.g. ru-RU)", text: $settings.speechLocale)
            }
            Section("Gemini") {
                SecureField("API key", text: $settings.apiKey)
                Text("Get one at aistudio.google.com/apikey. Stored in your Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Model", text: $settings.model)
                TextField("Voice (blank = default)", text: $settings.voice)
            }
            Section("Behaviour") {
                Picker("Action speed", selection: $settings.actionSpeed) {
                    ForEach(ActionSpeed.allCases) { Text($0.title).tag($0) }
                }
                Stepper("Pause before sending or deleting: \(Int(settings.confirmSeconds)) s",
                        value: $settings.confirmSeconds, in: 1...10, step: 1)
                VStack(alignment: .leading) {
                    Text("Custom instructions")
                    TextEditor(text: $settings.customInstructions)
                        .font(.system(size: 12))
                        .frame(height: 80)
                }
            }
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
        .frame(width: 560, height: 760)
    }

    @State private var customError: String?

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
