import AppKit
import Foundation
import Security
import SwiftUI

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
    /// Pause between typed chunks, in milliseconds.
    var textDelay: Int {
        switch self {
        case .deliberate: 30
        case .balanced: 8
        case .fast: 1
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

/// Who does the thinking.
enum BrainMode: String, CaseIterable, Identifiable, Sendable {
    case gemini, claude, hybrid
    var id: String { rawValue }
    var title: String {
        switch self {
        case .gemini: "Gemini Live — sees video, talks"
        case .claude: "Agent — reads the window as text (Claude, OpenCode, Codex…)"
        case .hybrid: "Hybrid — Gemini talks, the agent does long tasks"
        }
    }
}

/// The text-and-accessibility agent ("operator") and how Glidepath reaches it.
enum ClaudeTransport: String, CaseIterable, Identifiable, Sendable {
    case claudeCode, api, openCode, codex, geminiCLI, demo
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claudeCode: "Claude Code (your Pro/Max plan)"
        case .api: "Claude API (Anthropic key)"
        case .openCode: "OpenCode (any model you set up there)"
        case .codex: "Codex (your ChatGPT plan)"
        case .geminiCLI: "Gemini CLI (your Google account)"
        case .demo: "Demo planner (no AI, no network)"
        }
    }
    /// Short name for the HUD and messages.
    var shortName: String {
        switch self {
        case .claudeCode, .api: "Claude"
        case .openCode: "OpenCode"
        case .codex: "Codex"
        case .geminiCLI: "Gemini CLI"
        case .demo: "Demo"
        }
    }
}

/// The shortcut that opens Glidepath.
enum HotkeyChoice: String, CaseIterable, Identifiable, Sendable {
    case controlOptionSpace, controlSpace, commandShiftSpace, optionSpace
    var id: String { rawValue }
    var title: String {
        switch self {
        case .controlOptionSpace: "⌃⌥Space"
        case .controlSpace: "⌃Space (turn off the input-source shortcut first)"
        case .commandShiftSpace: "⇧⌘Space"
        case .optionSpace: "⌥Space"
        }
    }
}

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    @Published var model: String { didSet { defaults.set(model, forKey: "model") } }
    @Published var voice: String { didSet { defaults.set(voice, forKey: "voice") } }
    @Published var customInstructions: String {
        didSet {
            // At most 32 KB, like the reference product.
            if customInstructions.utf8.count > 32_768 {
                customInstructions = String(decoding: Data(customInstructions.utf8).prefix(32_768), as: UTF8.self)
            }
            defaults.set(customInstructions, forKey: "customInstructions")
        }
    }
    @Published var actionSpeed: ActionSpeed { didSet { defaults.set(actionSpeed.rawValue, forKey: "actionSpeed") } }
    @Published var confirmSeconds: Double { didSet { defaults.set(confirmSeconds, forKey: "confirmSeconds") } }
    @Published var mode: BrainMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    @Published var claudeTransport: ClaudeTransport { didSet { defaults.set(claudeTransport.rawValue, forKey: "claudeTransport") } }
    /// Model ID for the API, like claude-sonnet-5-5.
    @Published var claudeModel: String { didSet { defaults.set(claudeModel, forKey: "claudeModel") } }
    /// Model alias for Claude Code, like sonnet, haiku or opus.
    @Published var claudeCodeModel: String { didSet { defaults.set(claudeCodeModel, forKey: "claudeCodeModel") } }
    /// provider/model as OpenCode lists it, blank for its default.
    @Published var openCodeModel: String { didSet { defaults.set(openCodeModel, forKey: "openCodeModel") } }
    @Published var codexModel: String { didSet { defaults.set(codexModel, forKey: "codexModel") } }
    @Published var geminiCLIModel: String { didSet { defaults.set(geminiCLIModel, forKey: "geminiCLIModel") } }
    @Published var speakReplies: Bool { didSet { defaults.set(speakReplies, forKey: "speakReplies") } }
    /// Blank = the system language.
    @Published var speechLocale: String { didSet { defaults.set(speechLocale, forKey: "speechLocale") } }
    @Published var anthropicKey: String { didSet { scheduleAnthropicWrite() } }
    private var anthropicWrite: Task<Void, Never>?

    private func scheduleAnthropicWrite() {
        anthropicWrite?.cancel()
        anthropicWrite = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.anthropicWrite = nil
            Keychain.write(self.anthropicKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "anthropic-api-key")
        }
    }

    @Published var hotkey: HotkeyChoice { didSet { defaults.set(hotkey.rawValue, forKey: "hotkey") } }
    /// Terminals are not automated unless the user allows it.
    @Published var allowTerminals: Bool { didSet { defaults.set(allowTerminals, forKey: "allowTerminals") } }
    /// Daily listening-and-acting budget in minutes; 0 = no limit.
    @Published var usageBudgetMinutes: Int { didSet { defaults.set(usageBudgetMinutes, forKey: "usageBudgetMinutes") } }

    // MARK: Mascot

    @Published var mascotEnabled: Bool { didSet { defaults.set(mascotEnabled, forKey: "mascotEnabled") } }
    @Published var mascotFlies: Bool { didSet { defaults.set(mascotFlies, forKey: "mascotFlies") } }
    @Published var mascotBubble: Bool { didSet { defaults.set(mascotBubble, forKey: "mascotBubble") } }
    @Published var mascotCharacter: MascotCharacter { didSet { defaults.set(mascotCharacter.rawValue, forKey: "mascotCharacter") } }
    @Published var mascotSize: MascotSize { didSet { defaults.set(mascotSize.rawValue, forKey: "mascotSize") } }
    @Published var mascotTint: Color { didSet { defaults.set(Self.encode(mascotTint), forKey: "mascotTint") } }
    /// Home spot in global top-left points; -1 = the default corner.
    @Published var mascotHomeX: Double { didSet { defaults.set(mascotHomeX, forKey: "mascotHomeX") } }
    @Published var mascotHomeY: Double { didSet { defaults.set(mascotHomeY, forKey: "mascotHomeY") } }

    private static var customMascotURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glidepath/mascot", isDirectory: false)
    }

    /// Copies the user's picture or GIF into our folder and switches to it.
    func setCustomMascot(from url: URL) throws {
        let dir = Self.customMascotURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try Data(contentsOf: url)
        guard NSImage(data: data) != nil else { throw ClaudeError(message: "That file is not an image.") }
        guard data.count < 15_000_000 else { throw ClaudeError(message: "The image is too large (15 MB at most).") }
        try data.write(to: Self.customMascotURL, options: .atomic)
        customMascotImage = NSImage(data: data)
        mascotCharacter = .custom
    }

    /// The user's own mascot picture, read once.
    @Published private(set) var customMascotImage: NSImage?

    func loadCustomMascotImage() -> NSImage? { customMascotImage }

    private static func encode(_ color: Color) -> String {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? .systemBlue
        return "\(c.redComponent),\(c.greenComponent),\(c.blueComponent)"
    }

    private static func decode(_ text: String?) -> Color? {
        guard let parts = text?.split(separator: ",").compactMap({ Double($0) }), parts.count == 3 else { return nil }
        return Color(red: parts[0], green: parts[1], blue: parts[2])
    }

    @Published var apiKey: String { didSet { scheduleKeyWrite() } }
    private var keyWrite: Task<Void, Never>?

    /// Writes a pending key change right away, for quitting.
    func flushKey() {
        if let keyWrite {
            keyWrite.cancel()
            self.keyWrite = nil
            Keychain.write(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "gemini-api-key")
        }
        if let anthropicWrite {
            anthropicWrite.cancel()
            self.anthropicWrite = nil
            Keychain.write(anthropicKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "anthropic-api-key")
        }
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
        voice = defaults.string(forKey: "voice") ?? GeminiVoices.default
        customInstructions = defaults.string(forKey: "customInstructions") ?? ""
        actionSpeed = ActionSpeed(rawValue: defaults.string(forKey: "actionSpeed") ?? "") ?? .balanced
        let seconds = defaults.double(forKey: "confirmSeconds")
        confirmSeconds = seconds > 0 ? seconds : 3
        hotkey = HotkeyChoice(rawValue: defaults.string(forKey: "hotkey") ?? "") ?? .controlOptionSpace
        allowTerminals = defaults.object(forKey: "allowTerminals") as? Bool ?? false
        usageBudgetMinutes = defaults.object(forKey: "usageBudgetMinutes") as? Int ?? 120
        mascotEnabled = defaults.object(forKey: "mascotEnabled") as? Bool ?? true
        mascotFlies = defaults.object(forKey: "mascotFlies") as? Bool ?? true
        mascotBubble = defaults.object(forKey: "mascotBubble") as? Bool ?? true
        let character = MascotCharacter(rawValue: defaults.string(forKey: "mascotCharacter") ?? "") ?? .drop
        mascotCharacter = character
        mascotSize = MascotSize(rawValue: defaults.string(forKey: "mascotSize") ?? "") ?? .medium
        mascotTint = Self.decode(defaults.string(forKey: "mascotTint")) ?? character.defaultTint
        mascotHomeX = defaults.object(forKey: "mascotHomeX") as? Double ?? -1
        mascotHomeY = defaults.object(forKey: "mascotHomeY") as? Double ?? -1
        customMascotImage = (try? Data(contentsOf: Self.customMascotURL)).flatMap { NSImage(data: $0) }
        mode = BrainMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .gemini
        claudeTransport = ClaudeTransport(rawValue: defaults.string(forKey: "claudeTransport") ?? "") ?? .claudeCode
        claudeModel = defaults.string(forKey: "claudeModel") ?? "claude-sonnet-5-5"
        claudeCodeModel = defaults.string(forKey: "claudeCodeModel") ?? "sonnet"
        speakReplies = defaults.object(forKey: "speakReplies") as? Bool ?? true
        openCodeModel = defaults.string(forKey: "openCodeModel") ?? ""
        codexModel = defaults.string(forKey: "codexModel") ?? ""
        geminiCLIModel = defaults.string(forKey: "geminiCLIModel") ?? ""
        speechLocale = defaults.string(forKey: "speechLocale") ?? ""
        anthropicKey = Keychain.read(account: "anthropic-api-key")
            ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
            ?? ""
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
