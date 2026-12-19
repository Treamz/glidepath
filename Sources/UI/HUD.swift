import AppKit
import Combine
import SwiftUI

enum AgentStatus: Equatable {
    case idle, connecting, listening, thinking, acting(String), speaking, paused(String), error(String)

    /// For the log: the kind only, never labels or messages that may hold screen text.
    var logName: String {
        switch self {
        case .idle: "idle"
        case .connecting: "connecting"
        case .listening: "listening"
        case .thinking: "thinking"
        case .acting: "acting"
        case .speaking: "speaking"
        case .paused: "paused"
        case .error: "error"
        }
    }

    var title: String {
        switch self {
        case .idle: "Off"
        case .connecting: "Connecting…"
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .acting(let what): what
        case .speaking: "Speaking"
        case .paused(let why): why
        case .error(let message): message
        }
    }
}

struct PendingConfirmation: Equatable {
    var summary: String
    var secondsLeft: Int
    /// Review: waits for the user's yes instead of counting down.
    var explicit = false
}

@MainActor
final class HUDModel: ObservableObject {
    @Published var status: AgentStatus = .idle {
        didSet { if status != oldValue { Log.info("status: \(status.logName)") } }
    }
    @Published var userLine = ""
    @Published var modelLine = ""
    @Published var draft = ""
    @Published var micMuted = false
    @Published var level: Float = 0
    @Published var confirmation: PendingConfirmation?
    @Published var expanded = false
    @Published var modeTitle = ""
    /// Daily budget pause: the question, with a Continue button.
    @Published var usagePrompt: String?
    var onContinueUsage: () -> Void = {}
    /// Bumped to move keyboard focus into the text field (⌘D to typing).
    @Published var focusRequest = 0

    var onSubmit: (String) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onToggleMic: () -> Void = {}
    var onClose: () -> Void = {}
    var onConfirmNow: () -> Void = {}
    var onCancelConfirm: () -> Void = {}
    var onSettings: () -> Void = {}
}

/// The floating bar at the top centre of the screen.
@MainActor
final class HUDController {
    let model = HUDModel()
    private var panel: NSPanel?

    var isVisible: Bool { panel?.isVisible ?? false }

    func show() {
        if panel == nil {
            let panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 160),
                                     styleMask: [.nonactivatingPanel, .borderless],
                                     backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .statusBar
            panel.isMovableByWindowBackground = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let host = NSHostingView(rootView: HUDView(model: model))
            host.sizingOptions = []
            panel.contentView = host
            self.panel = panel
            // Grow and shrink with the content while staying pinned to the top of the screen.
            changes = model.objectWillChange
                .debounce(for: .milliseconds(30), scheduler: RunLoop.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.resizeIfNeeded() } }
        }
        place()
        panel?.orderFrontRegardless()
        if let panel { Log.info("hud shown at \(panel.frame)") }
    }

    private var changes: AnyCancellable?
    private var lastSize: NSSize = .zero

    /// Content changes (a new line, a countdown) only resize the bar, keeping its top edge
    /// where it is, so the mic level ticking doesn't move it and a dragged bar stays put.
    private func resizeIfNeeded() {
        guard let panel, panel.isVisible else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? .zero
        guard size.width >= 100, size.height >= 60, size != lastSize else { return }
        lastSize = size
        let f = panel.frame
        panel.setFrame(NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height),
                       display: true)
    }

    /// When it returns a rect (the mascot, in global top-left points), the panel opens beside it
    /// instead of at the top of the screen.
    var anchor: () -> CGRect? = { nil }

    private func place() {
        guard let panel, let screen = NSScreen.screens.first else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        var size = panel.contentView?.fittingSize ?? .zero
        // Before the first layout SwiftUI can report zero, which made an invisible window.
        if size.width < 100 || size.height < 60 { size = NSSize(width: 584, height: 150) }
        lastSize = size
        let visible = screen.visibleFrame
        var frame = NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 8,
                           width: size.width, height: size.height)
        if let a = anchor() {
            // Convert the mascot's rect to Cocoa coordinates, then sit above it, or below if there's no room.
            let full = screen.frame
            let mascot = NSRect(x: a.minX, y: full.maxY - a.maxY, width: a.width, height: a.height)
            frame.origin.x = mascot.midX - size.width / 2
            frame.origin.y = mascot.maxY + 4
            if frame.maxY > visible.maxY { frame.origin.y = mascot.minY - size.height - 4 }
            frame.origin.x = min(max(frame.minX, visible.minX + 8), visible.maxX - size.width - 8)
            frame.origin.y = min(max(frame.minY, visible.minY + 8), visible.maxY - size.height - 8)
        }
        panel.setFrame(frame, display: true)
    }

    func hide() { panel?.orderOut(nil) }

    func setPassThrough(_ value: Bool) {
        panel?.ignoresMouseEvents = value
    }

    /// Puts the keyboard in the bar's text field.
    func focusField() {
        NSApp.activate()
        panel?.makeKey()
        model.focusRequest += 1
    }

    /// True if the bar covers this point (global screen points, top-left origin).
    func covers(_ point: CGPoint) -> Bool {
        guard let panel, panel.isVisible, let main = NSScreen.screens.first else { return false }
        let f = panel.frame
        // Cocoa frames start at the bottom-left of the main screen; CGEvent points at its top-left.
        let topLeft = CGRect(x: f.minX, y: main.frame.maxY - f.maxY, width: f.width, height: f.height)
        return topLeft.insetBy(dx: -6, dy: -6).contains(point)
    }

    /// Takes the bar off screen for a moment, so a click under it lands on the app.
    func stepAside() { panel?.orderOut(nil) }
    func stepBack() { panel?.orderFrontRegardless() }

    /// Gives keyboard focus back to the app underneath. Returns true if the HUD had it.
    @discardableResult
    func yieldFocus() -> Bool {
        guard let panel, panel.isKeyWindow || NSApp.isActive else { return false }
        panel.makeFirstResponder(nil)
        // A non-activating panel can hold key focus while another app is frontmost;
        // ordering it out and back in drops that.
        if panel.isKeyWindow {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        if NSApp.isActive {
            if let previous = lastOtherApp, !previous.isTerminated { previous.activate() } else { NSApp.deactivate() }
        }
        return true
    }

    /// The last app other than ours to be frontmost, to hand focus back to.
    private var lastOtherApp: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?

    init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier { self?.lastOtherApp = app }
            }
        }
    }
}

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                StatusOrb(status: model.status, level: model.level)
                Text(model.status.title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                if !model.modeTitle.isEmpty {
                    Text(model.modeTitle)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                Spacer(minLength: 8)
                iconButton(model.micMuted ? "mic.slash.fill" : "mic.fill",
                           help: model.micMuted ? "Unmute" : "Mute", tint: model.micMuted ? .red : .primary) { model.onToggleMic() }
                iconButton("gearshape", help: "Settings") { model.onSettings() }
                Button(action: model.onStop) {
                    Text("Stop").font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Capsule().fill(Color.red.opacity(0.85)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .help("Stop the current task (Esc twice)")
                iconButton("xmark", help: "End session and hide") { model.onClose() }
            }

            if let confirm = model.confirmation {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange)
                    Text(confirm.explicit ? "Review: \(confirm.summary)" : "\(confirm.summary) — in \(confirm.secondsLeft)s")
                        .font(.system(size: 12, weight: .medium)).lineLimit(2)
                    Spacer()
                    Button("Cancel", action: model.onCancelConfirm).keyboardShortcut(.cancelAction)
                    Button(confirm.explicit ? "Do it" : "Do it now", action: model.onConfirmNow).keyboardShortcut(.defaultAction)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.15)))
            }

            if let usage = model.usagePrompt {
                HStack(spacing: 8) {
                    Image(systemName: "hourglass").foregroundStyle(.orange)
                    Text(usage).font(.system(size: 12, weight: .medium)).lineLimit(2)
                    Spacer()
                    Button("Continue", action: model.onContinueUsage).keyboardShortcut(.defaultAction)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.15)))
            }

            if !model.userLine.isEmpty || !model.modelLine.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if !model.userLine.isEmpty {
                        Text(model.userLine).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if !model.modelLine.isEmpty {
                        Text(model.modelLine).font(.system(size: 13, weight: .medium)).lineLimit(3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            TextField("Say it, or type here and press Return", text: $model.draft)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
                .focused($fieldFocused)
                .onChange(of: model.focusRequest) { fieldFocused = true }
                .onSubmit {
                    let text = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    model.onSubmit(text)
                    model.draft = ""
                }
        }
        .padding(14)
        .frame(width: 560)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.25), radius: 18, y: 6)
        )
        .padding(12)
    }

    private func iconButton(_ symbol: String, help: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct StatusOrb: View {
    let status: AgentStatus
    let level: Float

    private var color: Color {
        switch status {
        case .idle: .gray
        case .connecting, .thinking: .yellow
        case .listening: .green
        case .acting: .blue
        case .speaking: .purple
        case .paused: .orange
        case .error: .red
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.25))
                .frame(width: 22, height: 22)
                .scaleEffect(1 + CGFloat(status == .listening ? level : 0) * 0.8)
                .animation(.easeOut(duration: 0.12), value: level)
            Circle().fill(color).frame(width: 10, height: 10)
        }
        .frame(width: 26, height: 26)
    }
}
