import AppKit
import ApplicationServices

/// Which display the agent works on: the one holding the frontmost window, or else the pointer.
enum Displays {
    static func all() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// The union of all displays, in global top-left points.
    static var union: CGRect {
        all().map { CGDisplayBounds($0) }.reduce(CGRect.null) { $0.union($1) }
    }

    static func active() -> CGDirectDisplayID {
        let ids = all()
        guard ids.count > 1 else { return ids.first ?? CGMainDisplayID() }
        if let center = frontmostWindowCenter(), let hit = ids.first(where: { CGDisplayBounds($0).contains(center) }) {
            return hit
        }
        let mouse = CGEvent(source: nil)?.location ?? .zero
        return ids.first { CGDisplayBounds($0).contains(mouse) } ?? CGMainDisplayID()
    }

    static func index(of id: CGDirectDisplayID) -> Int { (all().firstIndex(of: id) ?? 0) + 1 }

    private static func frontmostWindowCenter() -> CGPoint? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.2)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let w = window as! AXUIElement // checked by the type id above
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &p)
        AXValueGetValue(size as! AXValue, .cgSize, &s)
        return CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
    }
}
