import AppKit

/// Notices when the user grabs the mouse or keyboard, so the agent yields,
/// and catches Esc pressed twice within a second as a Stop.
@MainActor
final class TakeoverMonitor {
    var onDoubleEscape: () -> Void = {}

    private var monitors: [Any] = []
    private var lastPointer = Date.distantPast
    private var lastKeyboard = Date.distantPast
    private var lastClick = Date.distantPast
    private var lastOwnInput = Date.distantPast
    private var lastEscape = Date.distantPast

    /// Separate quiet periods: a glance of the mouse is short, typing a bit longer,
    /// a click or drag longest (the user is clearly doing something).
    static let pointerQuiet: TimeInterval = 0.6
    static let keyboardQuiet: TimeInterval = 1.2
    static let clickQuiet: TimeInterval = 1.5

    /// True while the user is within any of the quiet periods.
    var userIsActive: Bool {
        let now = Date()
        return now.timeIntervalSince(lastPointer) < Self.pointerQuiet
            || now.timeIntervalSince(lastKeyboard) < Self.keyboardQuiet
            || now.timeIntervalSince(lastClick) < Self.clickQuiet
    }

    /// Which kind of input the user made last, for the log.
    var lastKind: String {
        let latest = max(lastPointer, lastKeyboard, lastClick)
        return latest == lastClick ? "click" : latest == lastKeyboard ? "keyboard" : "pointer"
    }

    /// Called (at most every half second) when the user touches input while a session runs.
    var onUserInput: () -> Void = {}
    private var lastNotified = Date.distantPast

    func markOwnInput() { lastOwnInput = Date() }

    func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let tagged = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == InputDriver.tag
            let type = event.type
            let keyCode = event.keyCode
            MainActor.assumeIsolated { self?.observe(type: type, keyCode: keyCode, tagged: tagged) }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            let keyCode = event.keyCode
            let tagged = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == InputDriver.tag
            if !tagged { MainActor.assumeIsolated { self?.observeEscape(keyCode: keyCode) } }
            return event
        }) {
            monitors.append(local)
        }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    private func observe(type: NSEvent.EventType, keyCode: UInt16, tagged: Bool) {
        guard !tagged else { return }
        // Cursor warps right after our own clicks show up as moves; ignore them briefly.
        if type == .mouseMoved, Date().timeIntervalSince(lastOwnInput) < 0.35 { return }
        if type == .keyDown { observeEscape(keyCode: keyCode) }
        let now = Date()
        switch type {
        case .keyDown: lastKeyboard = now
        case .leftMouseDown, .rightMouseDown, .leftMouseDragged: lastClick = now
        default: lastPointer = now
        }
        if now.timeIntervalSince(lastNotified) > 0.5 {
            lastNotified = now
            onUserInput()
        }
    }

    private func observeEscape(keyCode: UInt16) {
        guard keyCode == 53 else { return }
        let now = Date()
        if now.timeIntervalSince(lastEscape) < 1 {
            lastEscape = .distantPast
            onDoubleEscape()
        } else {
            lastEscape = now
        }
    }
}
