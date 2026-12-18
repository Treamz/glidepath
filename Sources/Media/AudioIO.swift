@preconcurrency import AVFoundation
import Foundation

/// Microphone in (16 kHz PCM for Gemini) and model voice out (24 kHz PCM from Gemini)
/// on one engine, so macOS voice processing can cancel the model's own voice from the mic.
final class AudioIO: @unchecked Sendable {
    /// Called on an audio thread with ~100 ms of 16 kHz, 16-bit mono PCM.
    var onMicChunk: (@Sendable (Data) -> Void)?
    /// Called on an audio thread with the input level, 0...1.
    var onLevel: (@Sendable (Float) -> Void)?
    /// Called on an audio thread with the raw mono mic buffer, for on-device speech recognition.
    var onMonoBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    /// Called when the input can't be converted or the engine can't restart.
    var onProblem: (@Sendable (String) -> Void)?

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    /// Whether macOS echo cancellation is on (it fails on some audio setups).
    private(set) var echoCancellation = false
    private let playFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var monoFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var playConverter: AVAudioConverter?
    private let lock = NSLock()
    private var muted = false
    private var pending = Data()
    private var configObserver: NSObjectProtocol?
    private var reportedProblem = false

    func start() throws {
        do {
            try build(voiceProcessing: true)
        } catch {
            // Voice processing refuses some device combinations (error -10875).
            // Start plainly instead; the app still works, just without echo cancellation.
            Log.info("audio: voice processing failed (\(error.localizedDescription)); retrying without it")
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()
            try build(voiceProcessing: false)
        }
        Log.info("audio: started, echo cancellation \(echoCancellation), input \(engine.inputNode.outputFormat(forBus: 0))")

        // A headset plugged in or AirPods connecting stops the engine; rebuild the tap and go on.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            do { try self.startEngine() } catch { self.onProblem?("Audio device changed and could not restart: \(error.localizedDescription)") }
        }
    }

    private func build(voiceProcessing: Bool) throws {
        let input = engine.inputNode
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        echoCancellation = voiceProcessing
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        try startEngine()
    }

    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let inFormat = input.outputFormat(forBus: 0)
        // Voice processing can hand us several channels; we send channel 0 only.
        let mono = AVAudioFormat(standardFormatWithSampleRate: inFormat.sampleRate, channels: 1)!
        lock.lock()
        monoFormat = mono
        converter = AVAudioConverter(from: mono, to: sendFormat)
        lock.unlock()
        if converter == nil { onProblem?("Microphone format \(inFormat) is not supported") }
        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
            self?.handleInput(buffer)
        }
        engine.prepare()
        if !engine.isRunning { try engine.start() }
        player.play()
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
    }

    func setMuted(_ value: Bool) {
        lock.lock(); muted = value; pending.removeAll(); lock.unlock()
    }

    // MARK: Playback

    func play(pcm24k data: Data) {
        let frames = data.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let out = buffer.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    /// Plays any PCM buffer (for example from the speech synthesizer), resampled to our output.
    func play(buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        if buffer.format == playFormat {
            player.scheduleBuffer(buffer, completionHandler: nil)
        } else {
            lock.lock()
            if playConverter?.inputFormat != buffer.format {
                playConverter = AVAudioConverter(from: buffer.format, to: playFormat)
            }
            let converter = playConverter
            lock.unlock()
            guard let converter else { return }
            let ratio = playFormat.sampleRate / buffer.format.sampleRate
            guard let out = AVAudioPCMBuffer(pcmFormat: playFormat,
                                             frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64) else { return }
            var consumed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, out.frameLength > 0 else { return }
            player.scheduleBuffer(out, completionHandler: nil)
        }
        if !player.isPlaying { player.play() }
    }

    /// Drop everything queued, for when the user talks over the model or presses Stop.
    func flushPlayback() {
        player.stop()
        player.play()
    }

    // MARK: Capture

    private func handleInput(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let isMuted = muted
        let converter = self.converter
        let monoFormat = self.monoFormat
        lock.unlock()

        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else {
            if !reportedProblem { reportedProblem = true; onProblem?("Microphone gives no float samples") }
            return
        }
        let count = Int(buffer.frameLength)
        var peak: Float = 0
        for i in 0..<count { peak = max(peak, abs(channel[i])) }
        onLevel?(isMuted ? 0 : min(1, peak * 2))
        guard !isMuted, let converter, let monoFormat,
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength) else { return }
        mono.frameLength = buffer.frameLength
        mono.floatChannelData![0].update(from: channel, count: count)
        onMonoBuffer?(mono)
        guard onMicChunk != nil else { return }

        let ratio = sendFormat.sampleRate / monoFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(count) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: sendFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        let chunk = Data(bytes: samples, count: Int(out.frameLength) * 2)

        lock.lock()
        pending.append(chunk)
        let ready = pending.count >= 3_200 ? pending : nil // 100 ms at 16 kHz
        if ready != nil { pending.removeAll(keepingCapacity: true) }
        lock.unlock()
        if let ready { onMicChunk?(ready) }
    }
}
