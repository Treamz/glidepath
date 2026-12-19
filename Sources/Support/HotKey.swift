import Carbon.HIToolbox
import Foundation

/// A system-wide hotkey through Carbon, which needs no Accessibility permission.
@MainActor
final class HotKey {
    private var ref: EventHotKeyRef?
    private let action: @MainActor () -> Void

    private static var registry: [UInt32: HotKey] = [:]
    private static var nextID: UInt32 = 1
    private static var handlerInstalled = false

    init(keyCode: UInt32, modifiers: UInt32, action: @escaping @MainActor () -> Void) {
        self.action = action
        let id = HotKey.nextID
        HotKey.nextID += 1
        HotKey.registry[id] = self

        // One handler for all hotkeys, installed once: a second one would fire every action twice.
        guard !HotKey.handlerInstalled else {
            let hotKeyID = EventHotKeyID(signature: OSType(0x474C4450), id: id)
            let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
            Log.info("hotkey registered: status \(status)")
            return
        }
        HotKey.handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let id = hotKeyID.id
            MainActor.assumeIsolated { HotKey.registry[id]?.action() }
            return noErr
        }, 1, &spec, nil, nil)

        let hotKeyID = EventHotKeyID(signature: OSType(0x474C4450), id: id) // "GLDP"
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        Log.info("hotkey registered: status \(status)")
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        HotKey.registry = HotKey.registry.filter { $0.value !== self }
    }

    /// The shortcut chosen in Settings.
    static func make(_ choice: HotkeyChoice, _ action: @escaping @MainActor () -> Void) -> HotKey {
        let modifiers: Int = switch choice {
        case .controlOptionSpace: controlKey | optionKey
        case .controlSpace: controlKey
        case .commandShiftSpace: cmdKey | shiftKey
        case .optionSpace: optionKey
        }
        return HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(modifiers), action: action)
    }
}
