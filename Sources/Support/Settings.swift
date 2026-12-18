import Foundation
import Security

/// How fast the on-screen pointer travels before an action lands.
enum ActionSpeed: String, CaseIterable, Identifiable, Sendable {
    case deliberate, balanced, fast
    var id: String { rawValue }
    var title: String {
        switch self {
        case .deliberate: "Deliberate"
        case .balanced: "Balanced"
        case .fast: "Fast"
        }
    }
    /// Seconds the ghost pointer takes to reach its target.
    var travel: Double {
        switch self {
        case .deliberate: 0.45
        case .balanced: 0.2
        case .fast: 0.06
        }
    }
}

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    @Published var model: String { didSet { defaults.set(model, forKey: "model") } }
    @Published var voice: String { didSet { defaults.set(voice, forKey: "voice") } }
    @Published var customInstructions: String { didSet { defaults.set(customInstructions, forKey: "customInstructions") } }
    @Published var actionSpeed: ActionSpeed { didSet { defaults.set(actionSpeed.rawValue, forKey: "actionSpeed") } }
    @Published var confirmSeconds: Double { didSet { defaults.set(confirmSeconds, forKey: "confirmSeconds") } }
    @Published var apiKey: String { didSet { scheduleKeyWrite() } }
    private var keyWrite: Task<Void, Never>?

    /// Writes a pending key change right away, for quitting.
    func flushKey() {
        guard let keyWrite else { return }
        keyWrite.cancel()
        self.keyWrite = nil
        Keychain.write(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "gemini-api-key")
    }

    /// Write to the Keychain once typing pauses, not on every keystroke.
    private func scheduleKeyWrite() {
        keyWrite?.cancel()
        keyWrite = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.keyWrite = nil
            Keychain.write(self.apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "gemini-api-key")
        }
    }

    private init() {
        model = defaults.string(forKey: "model") ?? "gemini-live-1"
        voice = defaults.string(forKey: "voice") ?? ""
        customInstructions = defaults.string(forKey: "customInstructions") ?? ""
        actionSpeed = ActionSpeed(rawValue: defaults.string(forKey: "actionSpeed") ?? "") ?? .balanced
        let seconds = defaults.double(forKey: "confirmSeconds")
        confirmSeconds = seconds > 0 ? seconds : 3
        apiKey = Keychain.read(account: "gemini-api-key")
            ?? ProcessInfo.processInfo.environment["GEMINI_API_KEY"]
            ?? ""
    }
}

enum Keychain {
    private static let service = "me.treamz.glidepath"

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    static func write(_ value: String, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}
