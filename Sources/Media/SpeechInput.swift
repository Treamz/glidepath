@preconcurrency import AVFoundation
import Foundation
import Speech

/// On-device speech-to-text with SpeechAnalyzer, for the Claude modes.
/// Finalized phrases arrive at each short pause, so work can start mid-sentence.
final class SpeechInput: @unchecked Sendable {
    /// Text still being heard (may change). Called on the main actor.
    var onVolatile: (@MainActor (String) -> Void)?
    /// A finished phrase. Called on the main actor.
    var onFinal: (@MainActor (String) -> Void)?

    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private let lock = NSLock()

    static func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }

    /// Prepares the recognizer, downloading the language model the first time.
    func start(localeIdentifier: String) async throws {
        let wanted = localeIdentifier.isEmpty ? Locale.current : Locale(identifier: localeIdentifier)
        var supported = await SpeechTranscriber.supportedLocale(equivalentTo: wanted)
        if supported == nil { supported = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale = supported else {
            throw ClaudeError(message: "On-device speech recognition is not available on this Mac.")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

        lock.withLock {
            self.analyzer = analyzer
            self.format = format
            self.converter = nil
            self.continuation = continuation
        }

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let final = result.isFinal
                    await MainActor.run {
                        if final { if !text.isEmpty { self?.onFinal?(text) } } else { self?.onVolatile?(text) }
                    }
                }
            } catch {
                NSLog("Glidepath speech error: \(error.localizedDescription)")
            }
        }
        try await analyzer.start(inputSequence: stream)
    }

    /// Feed a mono float buffer from the mic. Safe to call from the audio thread.
    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let format = self.format
        let continuation = self.continuation
        if let format, converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        let converter = self.converter
        lock.unlock()
        guard let continuation else { return }
        guard let format, format != buffer.format else {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        guard let converter else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
    }

    func stop() {
        lock.lock()
        let analyzer = self.analyzer
        continuation?.finish()
        continuation = nil
        self.analyzer = nil
        lock.unlock()
        resultsTask?.cancel()
        resultsTask = nil
        Task { await analyzer?.cancelAndFinishNow() }
    }
}
