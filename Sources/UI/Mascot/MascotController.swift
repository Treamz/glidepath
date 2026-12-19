import AppKit
import Combine
import SwiftUI

/// The on-screen character: rests at its home spot, flies to whatever the agent works on,
/// and opens the control panel when clicked.
@MainActor
final class MascotController {
    let model = MascotModel()
    var onTap: () -> Void = {}

    private let settings = Settings.shared
    private var window: NSPanel?
    /// Character centre, in global screen points with a top-left origin.
    private(set) var center: CGPoint = .zero
    private var flight: Timer?
    private var flightDone: CheckedContinuation<Void, Never>?
    private var homeTimer: Task<Void, Never>?
    private var bubbleTimer: Task<Void, Never>?
    private var dragStart: CGPoint?
    private var subscriptions: Set<AnyCancellable> = []

    var isVisible: Bool { window?.isVisible ?? false }

    /// The window's area in global top-left points, for keeping the panel and clicks clear of it.
    var frame: CGRect {
        guard let window, let main = NSScreen.screens.first else { return .zero }
        let f = window.frame
        return CGRect(x: f.minX, y: main.frame.maxY - f.maxY, width: f.width, height: f.height)
    }

    /// The character itself (not the bubble), in global top-left points.
    var characterFrame: CGRect {
        let s = model.size * 1.5
        return CGRect(x: center.x - s / 2, y: center.y - s / 2, width: s, height: s)
    }

    init() {
        applySettings()
        settings.objectWillChange
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applySettings() } }
            .store(in: &subscriptions)
    }

    // MARK: Showing

    func show() {
        guard settings.mascotEnabled else { return }
        if window == nil { makeWindow() }
        center = home
        place()
        window?.alphaValue = 0
        window?.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; window?.animator().alphaValue = 1 }
    }

    func hide() {
        cancelFlight()
        homeTimer?.cancel()
        window?.orderOut(nil)
        model.bubble = ""
    }

    private func makeWindow() {
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = MascotView(
            model: model,
            onTap: { [weak self] in
                self?.model.tapCount += 1
                self?.onTap()
            },
            onDrag: { [weak self] translation in self?.drag(by: translation) },
            onDragEnd: { [weak self] in self?.endDrag() })
        panel.contentView = NSHostingView(rootView: view)
        window = panel
    }

    private var windowSize: CGSize {
        CGSize(width: MascotView.width, height: MascotView.bubbleHeight + 4 + model.size * 1.5)
    }

    /// Where the character centre sits inside the window, from its top-left.
    private var anchor: CGPoint {
        CGPoint(x: MascotView.width / 2, y: MascotView.bubbleHeight + 4 + model.size * 0.75)
    }

    private func place() {
        guard let window, let main = NSScreen.screens.first else { return }
        let size = windowSize
        let topLeft = CGPoint(x: center.x - anchor.x, y: center.y - anchor.y)
        window.setFrame(NSRect(x: topLeft.x, y: main.frame.maxY - topLeft.y - size.height,
                               width: size.width, height: size.height), display: true)
    }

    // MARK: Home

    private var home: CGPoint {
        if settings.mascotHomeX >= 0, settings.mascotHomeY >= 0 {
            let p = CGPoint(x: settings.mascotHomeX, y: settings.mascotHomeY)
            if Displays.all().contains(where: { CGDisplayBounds($0).insetBy(dx: 20, dy: 20).contains(p) }) { return p }
        }
        // Bottom-right of the visible area, clear of the Dock.
        guard let screen = NSScreen.screens.first else { return CGPoint(x: 200, y: 200) }
        let visible = screen.visibleFrame
        let full = screen.frame
        return CGPoint(x: visible.maxX - model.size * 1.1, y: full.maxY - visible.minY - model.size * 1.1)
    }

    /// After the agent stops acting for a moment, glide back home.
    private func scheduleHome() {
        homeTimer?.cancel()
        homeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, !Task.isCancelled else { return }
            await self.travel(to: self.home, duration: 0.7)
            guard !Task.isCancelled else { return }
            self.window?.ignoresMouseEvents = false
            self.model.look = .zero
        }
    }

    // MARK: Flying

    /// Flies so that the character hovers just beside `target` (global top-left points),
    /// never on top of it, so it can't block the click.
    /// Returns false when the mascot is hidden or set not to fly, so the ghost pointer is used.
    @discardableResult
    func fly(to target: CGPoint, label: String, duration: Double) async -> Bool {
        guard isVisible, settings.mascotFlies else { return false }
        defer { scheduleHome() }
        homeTimer?.cancel()
        window?.ignoresMouseEvents = true
        let bounds = Displays.all().map { CGDisplayBounds($0) }.first { $0.contains(target) } ?? Displays.union
        let gap = model.size * 0.7
        var dx = gap, dy = -gap
        if target.x + dx + model.size > bounds.maxX { dx = -gap }
        if target.y + dy - model.size - MascotView.bubbleHeight < bounds.minY { dy = gap }
        let dest = CGPoint(x: target.x + dx, y: target.y + dy)
        // Eyes on the target.
        model.look = CGVector(dx: dx > 0 ? -0.8 : 0.8, dy: dy < 0 ? 0.7 : -0.7)
        if !label.isEmpty { say(label, user: false, hold: 1.6) }
        let distance = hypot(dest.x - center.x, dest.y - center.y)
        let time = max(duration, min(0.55, Double(distance) / 2400)) * (distance < 4 ? 0 : 1)
        await travel(to: dest, duration: time)
        return true
    }

    /// Lets synthetic clicks through the mascot while the agent acts near it.
    func setPassThrough(_ value: Bool) {
        window?.ignoresMouseEvents = value || flight != nil
    }

    private func travel(to dest: CGPoint, duration: Double) async {
        cancelFlight()
        let start = center
        // Reduce Motion: jump instead of flying.
        guard duration > 0.01, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            center = dest
            place()
            return
        }
        model.facingLeft = dest.x < start.x - 4
        // A gentle arc: lift the midpoint a little.
        let lift = min(80, hypot(dest.x - start.x, dest.y - start.y) * 0.18)
        let control = CGPoint(x: (start.x + dest.x) / 2, y: min(start.y, dest.y) - lift)
        let began = Date()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            flightDone = continuation
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let raw = min(1, Date().timeIntervalSince(began) / duration)
                    let t = raw < 0.5 ? 4 * raw * raw * raw : 1 - pow(-2 * raw + 2, 3) / 2 // ease in-out
                    let u = 1 - t
                    let x = u * u * start.x + 2 * u * t * control.x + t * t * dest.x
                    let y = u * u * start.y + 2 * u * t * control.y + t * t * dest.y
                    let vx = x - self.center.x
                    self.center = CGPoint(x: x, y: y)
                    self.model.tilt = max(-1, min(1, Double(vx) / 25))
                    self.place()
                    if raw >= 1 {
                        self.model.tilt = 0
                        self.finishFlight()
                    }
                }
            }
            // Common modes, so an open menu or a drag doesn't freeze the flight (and the tool call).
            RunLoop.main.add(timer, forMode: .common)
            flight = timer
        }
    }

    private func finishFlight() {
        flight?.invalidate()
        flight = nil
        flightDone?.resume()
        flightDone = nil
    }

    private func cancelFlight() {
        finishFlight()
        model.tilt = 0
    }

    // MARK: Dragging

    private func drag(by translation: CGSize) {
        guard flight == nil else { return }
        if dragStart == nil { dragStart = center; homeTimer?.cancel() }
        guard let start = dragStart else { return }
        center = CGPoint(x: start.x + translation.width, y: start.y + translation.height)
        place()
    }

    private func endDrag() {
        guard dragStart != nil else { return }
        dragStart = nil
        settings.mascotHomeX = center.x
        settings.mascotHomeY = center.y
    }

    // MARK: Bubble

    /// Shows a line above the character; it fades after `hold` seconds without updates.
    func say(_ text: String, user: Bool, hold: Double = 4) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let short = trimmed.count > 140 ? "…" + trimmed.suffix(140) : trimmed
        withAnimation(.easeOut(duration: 0.15)) {
            model.bubble = short
            model.bubbleIsUser = user
        }
        bubbleTimer?.cancel()
        bubbleTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(hold))
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.3)) { self.model.bubble = "" }
        }
    }

    func setMood(_ status: AgentStatus) {
        let mood = MascotMood(status)
        if model.mood != mood { model.mood = mood }
        if case .error(let message) = status { say(message, user: false, hold: 6) }
    }

    /// Mouth movement from the model's voice (0…1).
    func voice(level: Float) {
        model.speakLevel = level
        model.speakAt = Date()
    }

    // MARK: Settings

    private func applySettings() {
        model.character = settings.mascotCharacter
        model.tint = settings.mascotTint
        model.showsBubble = settings.mascotBubble
        let newSize = settings.mascotSize.points
        if model.size != newSize { model.size = newSize; place() }
        model.customImage = settings.mascotCharacter == .custom ? settings.loadCustomMascotImage() : nil
        if !settings.mascotEnabled { hide() }
    }
}
