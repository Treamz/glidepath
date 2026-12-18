import AppKit
import CoreGraphics
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// Captures the main display about once a second (and right after each action)
/// as a JPEG for Gemini. Our own HUD and overlay are left out of the picture.
@MainActor
final class ScreenStreamer {
    var onFrame: (Data) -> Void = { _ in }

    /// Longest side of the frame sent to the model, in pixels.
    private let maxSide: CGFloat = 1536
    private var timer: Timer?
    private var lastFrame: Data?
    private var lastSentAt = Date.distantPast
    private var capturing = false
    private var lastCaptureAt = Date.distantPast

    func start() {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.capture(force: false) }
        }
        Task { await capture(force: true) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        lastFrame = nil
    }

    /// Send a fresh frame now, for right after an action changed the screen.
    func captureSoon() async {
        // Only while streaming to Gemini; Claude takes screenshots on request instead.
        guard timer != nil else { return }
        // Keep at least half a second between frames: the model takes about 1 FPS.
        let wait = 0.5 - Date().timeIntervalSince(lastCaptureAt)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        // A timer capture may have started before the action; wait for it, then take a new one.
        var spins = 0
        while capturing, spins < 40 { try? await Task.sleep(for: .milliseconds(25)); spins += 1 }
        await capture(force: true)
    }

    private func capture(force: Bool) async {
        guard !capturing else { return }
        capturing = true
        defer { capturing = false }
        lastCaptureAt = Date()
        guard let image = await Self.grab(maxSide: maxSide), let jpeg = Self.jpeg(image) else { return }
        // Skip unchanged frames, but still send one every 10 s to keep the session warm.
        if !force, jpeg == lastFrame, Date().timeIntervalSince(lastSentAt) < 10 { return }
        lastFrame = jpeg
        lastSentAt = Date()
        onFrame(jpeg)
    }

    /// One JPEG of the main display, without our own windows.
    static func snapshot(maxSide: CGFloat) async -> Data? {
        guard let image = await grab(maxSide: maxSide) else { return nil }
        return jpeg(image)
    }

    private static func grab(maxSide: CGFloat) async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else { return nil }
            let ourPID = ProcessInfo.processInfo.processIdentifier
            let ours = content.applications.filter { $0.processID == ourPID }
            let filter = SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: [])
            let config = SCStreamConfiguration()
            let scale = min(1, maxSide / CGFloat(max(display.width, display.height)))
            config.width = Int(CGFloat(display.width) * scale)
            config.height = Int(CGFloat(display.height) * scale)
            config.showsCursor = true
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            NSLog("Glidepath capture error: \(error.localizedDescription)")
            return nil
        }
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
