import AppKit
import CoreGraphics
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// Captures the active display (the one with the frontmost window) about once a second,
/// and right after each action, as a JPEG for Gemini. Our own windows are left out, and
/// blank frames (all black or one flat colour, as while the screen sleeps) are not sent.
@MainActor
final class ScreenStreamer {
    var onFrame: (Data) -> Void = { _ in }
    /// Called when the agent's display changes, with its number and the display count.
    var onDisplayChange: (Int, Int) -> Void = { _, _ in }
    /// The display the last frame showed; coordinates refer to it.
    private(set) var displayID: CGDirectDisplayID = CGMainDisplayID()
    /// The display of the frame the model has actually been sent, which may lag a display switch.
    private(set) var shownDisplayID: CGDirectDisplayID = CGMainDisplayID()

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

    var isStreaming: Bool { timer != nil }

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
        let target = await Task.detached { Displays.active() }.value
        if target != displayID {
            displayID = target
            lastFrame = nil
            onDisplayChange(Displays.index(of: target), Displays.all().count)
        }
        let began = Date()
        guard let image = await Self.grab(maxSide: maxSide, display: displayID) else { return }
        if !force, Self.isBlank(image) { return }
        guard let jpeg = Self.jpeg(image) else { return }
        Metrics.capture(ms: Int(Date().timeIntervalSince(began) * 1000), bytes: jpeg.count)
        // Skip unchanged frames, but still send one every 10 s to keep the session warm.
        if !force, jpeg == lastFrame, Date().timeIntervalSince(lastSentAt) < 10 { return }
        lastFrame = jpeg
        lastSentAt = Date()
        shownDisplayID = displayID
        onFrame(jpeg)
    }

    /// One JPEG of a display, without our own windows.
    static func snapshot(maxSide: CGFloat, display: CGDirectDisplayID) async -> Data? {
        guard let image = await grab(maxSide: maxSide, display: display) else { return nil }
        return jpeg(image)
    }

    /// A frame with almost no variation carries nothing for the model.
    private static func isBlank(_ image: CGImage) -> Bool {
        let w = 32, h = 18
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var lo = 255, hi = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let v = (Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2])) / 3
            lo = min(lo, v); hi = max(hi, v)
        }
        return hi - lo < 6
    }

    private static func grab(maxSide: CGFloat, display wanted: CGDirectDisplayID) async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == wanted })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return nil }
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
            Log.info("capture error: \(error.localizedDescription)")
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
