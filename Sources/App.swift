import AppKit
import ApplicationServices
import Combine

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var agent: Agent!
    private var hotKey: HotKey?
    private var statusItem: NSStatusItem?

    static func main() {
        if CommandLine.arguments.contains("--mcp-bridge") { MCPBridge.run() }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Writing to a Claude Code process that just died must fail quietly, not kill the app.
        signal(SIGPIPE, SIG_IGN)
        agent = Agent()
        registerHotKey()
        hotKeyWatch = Settings.shared.$hotkey.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.registerHotKey() } }
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Glidepath")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Glidepath", action: #selector(open), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Stop Task", action: #selector(stopTask), keyEquivalent: "").target = self
        menu.addItem(withTitle: "End Session", action: #selector(endSession), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Glidepath", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
        registerHotKey()

        if let i = CommandLine.arguments.firstIndex(of: "--demo") {
            let n = CommandLine.arguments.count > i + 1 ? Int(CommandLine.arguments[i + 1]) ?? 1 : 1
            agent.runDemo(n)
            return
        }
        let s = Settings.shared
        if (s.mode != .claude && s.apiKey.isEmpty) || !CGPreflightScreenCaptureAccess() || !AXIsProcessTrusted() {
            agent.settingsWindow.show()
        }
    }

    /// Opening the app again (Finder, Spotlight, `open`) brings up Settings,
    /// since the menu bar icon can hide behind the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        agent.settingsWindow.show()
        return false
    }

    private var hotKeyWatch: AnyCancellable?

    private func registerHotKey() {
        hotKey?.unregister()
        hotKey = HotKey.make(Settings.shared.hotkey) { [weak self] in self?.agent.toggle() }
        statusItem?.menu?.items.first?.title = "Open Glidepath  \(Settings.shared.hotkey.title.components(separatedBy: " ").first ?? "")"
    }

    func applicationWillTerminate(_ notification: Notification) {
        Settings.shared.flushKey()
        agent.endSession()
    }

    @objc private func open() { if !agent.hud.isVisible { agent.toggle() } }
    @objc private func stopTask() { agent.stopTask() }
    @objc private func endSession() { agent.endSession() }
    @objc private func settings() { agent.settingsWindow.show() }
}
