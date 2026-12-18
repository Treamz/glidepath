@preconcurrency import AVFoundation
import NaturalLanguage

/// Reads Claude's replies aloud through our own audio engine, so voice processing
/// cancels them from the mic and the user can talk over them.
@MainActor
final class Speaker {
    private let synthesizer = AVSpeechSynthesizer()
    private weak var audio: AudioIO?
    private(set) var speakingUntil = Date.distantPast

    init(audio: AudioIO) {
        self.audio = audio
    }

    func say(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let audio else { return }
        let utterance = AVSpeechUtterance(string: trimmed)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        if let language = recognizer.dominantLanguage?.rawValue {
            utterance.voice = AVSpeechSynthesisVoice(language: language)
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.08
        speakingUntil = Date().addingTimeInterval(Double(trimmed.count) / 14)
        synthesizer.write(utterance, toBufferCallback: Self.player(for: audio))
    }

    /// Built outside the main actor: the synthesizer calls it on its own thread.
    private nonisolated static func player(for audio: AudioIO) -> AVSpeechSynthesizer.BufferCallback {
        { buffer in
            if let pcm = buffer as? AVAudioPCMBuffer { audio.play(buffer: pcm) }
        }
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        audio?.flushPlayback()
        speakingUntil = .distantPast
    }
}
