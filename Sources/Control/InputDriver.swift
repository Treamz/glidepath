import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Posts mouse and keyboard events. Every event we post is tagged so the
/// takeover monitor can tell the user's own input from ours.
enum InputDriver {
    static let tag: Int64 = 0x474C_4450 // "GLDP"

    nonisolated(unsafe) private static let source: CGEventSource? = {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = tag
        return source
    }()

    private static func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        event.post(tap: .cghidEventTap)
    }

    // MARK: Mouse

    static func move(to point: CGPoint) {
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
    }

    static func click(at point: CGPoint, right: Bool = false, count: Int = 1) {
        let button: CGMouseButton = right ? .right : .left
        let down: CGEventType = right ? .rightMouseDown : .leftMouseDown
        let up: CGEventType = right ? .rightMouseUp : .leftMouseUp
        move(to: point)
        for n in 1...max(1, min(3, count)) {
            for type in [down, up] {
                let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                post(event)
            }
        }
    }

    /// Buttons and modifier keys we currently hold down, so `releaseAll` can let go of them.
    nonisolated(unsafe) private static var heldButtons: Set<UInt32> = []
    nonisolated(unsafe) private static var heldModifiers: Set<UInt16> = []
    /// Bumped by `releaseAll`. A drag or hold started under an older generation stops at once.
    nonisolated(unsafe) private static var generation: UInt64 = 0
    private static let heldLock = NSLock()

    private static func setHeld(_ button: CGMouseButton, _ down: Bool) {
        heldLock.withLock {
            if down { heldButtons.insert(button.rawValue) } else { heldButtons.remove(button.rawValue) }
        }
    }

    /// Drags through every point of `path` (at least start and end), checking `shouldContinue`
    /// between steps. If stopped half-way the button is released where it is.
    @MainActor
    static func drag(path: [CGPoint], shouldContinue: () -> Bool = { true }) async {
        guard let start = path.first, path.count >= 2 else { return }
        let started = generation
        move(to: start)
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left))
        setHeld(.left, true)
        var last = start
        defer {
            // releaseAll may have already let go; a second mouse-up is harmless.
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: last, mouseButton: .left))
            setHeld(.left, false)
        }
        for next in path.dropFirst() {
            let steps = max(4, Int(hypot(next.x - last.x, next.y - last.y) / 25))
            let from = last
            for i in 1...steps {
                guard shouldContinue(), generation == started else { return }
                let t = CGFloat(i) / CGFloat(steps)
                let p = CGPoint(x: from.x + (next.x - from.x) * t, y: from.y + (next.y - from.y) * t)
                post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left))
                last = p
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    @MainActor
    static func drag(from start: CGPoint, to end: CGPoint) async {
        await drag(path: [start, end])
    }

    /// Presses and holds the left button for `milliseconds` (long-press menus, confirm-by-holding).
    @MainActor
    static func hold(at point: CGPoint, milliseconds: Int, shouldContinue: () -> Bool = { true }) async {
        let started = generation
        move(to: point)
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left))
        setHeld(.left, true)
        let until = Date().addingTimeInterval(Double(max(50, min(5_000, milliseconds))) / 1000)
        while Date() < until, shouldContinue(), generation == started { try? await Task.sleep(for: .milliseconds(20)) }
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left))
        setHeld(.left, false)
    }

    /// Lets go of every button and modifier we may be holding. Called on Stop and whenever
    /// the user takes over, so nothing stays pressed behind their back.
    static func releaseAll() {
        let location = CGEvent(source: nil)?.location ?? .zero
        let (held, modifiers) = heldLock.withLock { () -> (Set<UInt32>, Set<UInt16>) in
            let h = heldButtons
            let m = heldModifiers
            heldButtons.removeAll()
            heldModifiers.removeAll()
            generation &+= 1
            return (h, m)
        }
        for raw in held {
            let button = CGMouseButton(rawValue: raw) ?? .left
            let type: CGEventType = button == .right ? .rightMouseUp : button == .left ? .leftMouseUp : .otherMouseUp
            post(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: button))
        }
        // Only modifiers we ourselves pressed down, so a user holding ⌘ keeps it.
        for code in modifiers {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
            event?.flags = []
            post(event)
        }
    }

    static func scroll(at point: CGPoint, dx: Int32, dy: Int32) {
        move(to: point)
        post(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
    }

    // MARK: Keyboard

    /// Types any text, Cyrillic and emoji included, whatever the keyboard layout.
    /// `shouldContinue` is checked between chunks so Stop can cut a long text short.
    @MainActor
    static func type(_ text: String, delayMilliseconds: Int = 8, shouldContinue: () -> Bool = { true }) async {
        let units = Array(text.utf16)
        var index = 0
        while index < units.count {
            guard shouldContinue() else { return }
            // Newlines and tabs as real keys so text fields react to them.
            if units[index] == 10 || units[index] == 13 { pressKey(UInt16(kVK_Return), flags: [.maskShift]); index += 1; continue }
            if units[index] == 9 { pressKey(UInt16(kVK_Tab), flags: []); index += 1; continue }
            var end = index
            while end < units.count, end - index < 16, ![9, 10, 13].contains(units[end]) { end += 1 }
            // Don't split a surrogate pair (emoji) across two events.
            if end < units.count, end - index > 1, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            var chunk = Array(units[index..<end])
            for keyDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                event?.flags = []
                event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                post(event)
            }
            index = end
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
        }
    }

    static func pressKey(_ code: UInt16, flags: CGEventFlags) {
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: keyDown)
            event?.flags = flags
            post(event)
        }
    }

    /// Press and hold a modifier until `releaseAll` or `releaseModifier`.
    static func holdModifier(_ code: UInt16) {
        heldLock.withLock { _ = heldModifiers.insert(code) }
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        event?.flags = []
        post(event)
    }

    static func releaseModifier(_ code: UInt16) {
        heldLock.withLock { _ = heldModifiers.remove(code) }
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        event?.flags = []
        post(event)
    }

    /// Presses a combo like "cmd+shift+t", "return", "escape", "cmd+space".
    /// Returns nil on success or the part it could not understand.
    static func press(combo: String) -> String? {
        switch parse(combo) {
        case .failure(let bad): return bad.part
        case .success(let parsed): pressKey(parsed.keyCode, flags: parsed.flags); return nil
        }
    }

    struct Combo { let flags: CGEventFlags; let keyCode: UInt16 }
    struct BadKey: Error { let part: String }

    /// The one parser for key combos, shared with the safety guard.
    static func parse(_ combo: String) -> Result<Combo, BadKey> {
        var flags: CGEventFlags = []
        var keyCode: UInt16?
        for raw in combo.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch raw {
            case "cmd", "command", "meta", "super", "win", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default:
                guard let code = KeyCodes.code(for: raw) else { return .failure(BadKey(part: raw)) }
                keyCode = code
            }
        }
        guard let keyCode else { return .failure(BadKey(part: combo)) }
        return .success(Combo(flags: flags, keyCode: keyCode))
    }
}

enum KeyCodes {
    static func code(for name: String) -> UInt16? {
        if let named = named[name] { return named }
        if name.count == 1, let ch = name.first, let code = characters[ch] { return code }
        return nil
    }

    private static let named: [String: UInt16] = [
        "return": UInt16(kVK_Return), "enter": UInt16(kVK_Return), "tab": UInt16(kVK_Tab),
        "space": UInt16(kVK_Space), "delete": UInt16(kVK_Delete), "backspace": UInt16(kVK_Delete),
        "forwarddelete": UInt16(kVK_ForwardDelete), "del": UInt16(kVK_ForwardDelete),
        "escape": UInt16(kVK_Escape), "esc": UInt16(kVK_Escape),
        "left": UInt16(kVK_LeftArrow), "right": UInt16(kVK_RightArrow),
        "up": UInt16(kVK_UpArrow), "down": UInt16(kVK_DownArrow),
        "home": UInt16(kVK_Home), "end": UInt16(kVK_End),
        "pageup": UInt16(kVK_PageUp), "pagedown": UInt16(kVK_PageDown),
        "f1": UInt16(kVK_F1), "f2": UInt16(kVK_F2), "f3": UInt16(kVK_F3), "f4": UInt16(kVK_F4),
        "f5": UInt16(kVK_F5), "f6": UInt16(kVK_F6), "f7": UInt16(kVK_F7), "f8": UInt16(kVK_F8),
        "f9": UInt16(kVK_F9), "f10": UInt16(kVK_F10), "f11": UInt16(kVK_F11), "f12": UInt16(kVK_F12),
    ]

    private static let characters: [Character: UInt16] = [
        "a": UInt16(kVK_ANSI_A), "b": UInt16(kVK_ANSI_B), "c": UInt16(kVK_ANSI_C), "d": UInt16(kVK_ANSI_D),
        "e": UInt16(kVK_ANSI_E), "f": UInt16(kVK_ANSI_F), "g": UInt16(kVK_ANSI_G), "h": UInt16(kVK_ANSI_H),
        "i": UInt16(kVK_ANSI_I), "j": UInt16(kVK_ANSI_J), "k": UInt16(kVK_ANSI_K), "l": UInt16(kVK_ANSI_L),
        "m": UInt16(kVK_ANSI_M), "n": UInt16(kVK_ANSI_N), "o": UInt16(kVK_ANSI_O), "p": UInt16(kVK_ANSI_P),
        "q": UInt16(kVK_ANSI_Q), "r": UInt16(kVK_ANSI_R), "s": UInt16(kVK_ANSI_S), "t": UInt16(kVK_ANSI_T),
        "u": UInt16(kVK_ANSI_U), "v": UInt16(kVK_ANSI_V), "w": UInt16(kVK_ANSI_W), "x": UInt16(kVK_ANSI_X),
        "y": UInt16(kVK_ANSI_Y), "z": UInt16(kVK_ANSI_Z),
        "0": UInt16(kVK_ANSI_0), "1": UInt16(kVK_ANSI_1), "2": UInt16(kVK_ANSI_2), "3": UInt16(kVK_ANSI_3),
        "4": UInt16(kVK_ANSI_4), "5": UInt16(kVK_ANSI_5), "6": UInt16(kVK_ANSI_6), "7": UInt16(kVK_ANSI_7),
        "8": UInt16(kVK_ANSI_8), "9": UInt16(kVK_ANSI_9),
        "-": UInt16(kVK_ANSI_Minus), "=": UInt16(kVK_ANSI_Equal), "[": UInt16(kVK_ANSI_LeftBracket),
        "]": UInt16(kVK_ANSI_RightBracket), ";": UInt16(kVK_ANSI_Semicolon), "'": UInt16(kVK_ANSI_Quote),
        ",": UInt16(kVK_ANSI_Comma), ".": UInt16(kVK_ANSI_Period), "/": UInt16(kVK_ANSI_Slash),
        "\\": UInt16(kVK_ANSI_Backslash), "`": UInt16(kVK_ANSI_Grave),
    ]
}
