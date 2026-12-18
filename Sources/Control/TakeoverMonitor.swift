import AppKit

/// Notices when the user grabs the mouse or keyboard, so the agent yields,
/// and catches Esc pressed twice within a second as a Stop.
@MainActor
final class TakeoverMonitor {
    var onDoubleEscape: () -> Void = {}

    private var monitors: [Any] = []
    private var lastUserInput = Date.distantPast
    private var lastOwnInput = Date.distantPast
    private var lastEscape = Date.distantPast

    /// True while the user has touched the mouse or keyboard in the last 1.2 s.
    var userIsActive: Bool { Date().timeIntervalSince(lastUserInput) < 1.2 }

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
        lastUserInput = Date()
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
