import Foundation

/// One function call the model asked for.
struct ToolCall: @unchecked Sendable {
    let id: String
    let name: String
    let args: [String: Any]
}

enum LiveEvent: @unchecked Sendable {
    case ready
    case audio(Data)                 // 24 kHz, 16-bit, mono, little-endian
    case userTranscript(String)
    case modelTranscript(String)
    case interrupted                 // the user talked over the model
    case turnComplete
    case toolCalls([ToolCall])
    case toolCancelled([String])
    case closed(reason: String, willReconnect: Bool)
}

/// The Gemini Live `BidiGenerateContent` session over a raw WebSocket.
/// Keeps itself alive across server resets with session resumption.
@MainActor
final class LiveClient {
    struct Config {
        var apiKey: String
        var model: String
        var voice: String
        var systemInstruction: String
        var functionDeclarations: [[String: Any]]
    }

    var onEvent: (LiveEvent) -> Void = { _ in }

    private let config: Config
    private var task: URLSessionWebSocketTask?
    private var resumeHandle: String?
    private var isSetUp = false
    private var closedByUs = false
    private var reconnects = 0
    private var setupAt: Date?
    /// Text and tool responses wait here while (re)connecting; audio and frames are just dropped.
    private var outbox: [[String: Any]] = []

    init(config: Config) {
        self.config = config
    }

    // MARK: Connection

    func connect() {
        closedByUs = false
        isSetUp = false
        Log.info("gemini: connecting, model \(config.model), resuming \(resumeHandle != nil)")
        let endpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        var components = URLComponents(string: endpoint)!
        components.queryItems = [URLQueryItem(name: "key", value: config.apiKey)]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 30
        let task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = 32 * 1024 * 1024
        self.task = task
        task.resume()
        send(["setup": setupPayload()], force: true)
        receive(on: task)
    }

    func close() {
        closedByUs = true
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        isSetUp = false
    }

    private func setupPayload() -> [String: Any] {
        var generation: [String: Any] = ["responseModalities": ["AUDIO"]]
        if !config.voice.isEmpty {
            generation["speechConfig"] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": config.voice]]]
        }
        var resumption: [String: Any] = [:]
        if let resumeHandle { resumption["handle"] = resumeHandle }
        return [
            "model": "models/\(config.model)",
            "generationConfig": generation,
            "systemInstruction": ["parts": [["text": config.systemInstruction]]],
            "tools": [["functionDeclarations": config.functionDeclarations]],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            // Audio + video sessions end after 2 minutes without this.
            "contextWindowCompression": ["slidingWindow": [String: Any]()],
            "sessionResumption": resumption,
        ]
    }

    // MARK: Input

    func sendAudio(_ pcm16k: Data) {
        guard isSetUp else { return }
        send(["realtimeInput": ["audio": ["data": pcm16k.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
    }

    func sendAudioStreamEnd() {
        guard isSetUp else { return }
        send(["realtimeInput": ["audioStreamEnd": true]])
    }

    func sendFrame(_ jpeg: Data) {
        guard isSetUp else { return }
        send(["realtimeInput": ["video": ["data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"]]])
    }

    func sendText(_ text: String) {
        sendOrQueue(["realtimeInput": ["text": text]])
    }

    /// Background context that should not trigger a reply (turnComplete false).
    func sendContext(_ text: String) {
        guard isSetUp else { return }
        send(["clientContent": ["turns": [["role": "user", "parts": [["text": text]]]], "turnComplete": false]])
    }

    func sendToolResponses(_ responses: [[String: Any]]) {
        guard !responses.isEmpty else { return }
        sendOrQueue(["toolResponse": ["functionResponses": responses]])
    }

    private func sendOrQueue(_ message: [String: Any]) {
        if isSetUp { send(message) } else { outbox.append(message) }
    }

    private func send(_ object: [String: Any], force: Bool = false) {
        guard let task, force || isSetUp,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { error in
            if let error { Log.info("send error: \(error.localizedDescription)") }
        }
    }

    // MARK: Output

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            let payload: Data?
            var failure: String?
            switch result {
            case .success(.string(let text)): payload = Data(text.utf8)
            case .success(.data(let data)): payload = data
            case .success: payload = nil
            case .failure(let error): payload = nil; failure = error.localizedDescription
            }
            let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
            let closeCode = task.closeCode.rawValue
            Task { @MainActor in
                guard let self, self.task === task else { return }
                if let failure {
                    self.handleClose(reason: closeReason ?? "\(failure) (code \(closeCode))", code: closeCode)
                    return
                }
                if let payload,
                   let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                    self.handle(object)
                }
                self.receive(on: task)
            }
        }
    }

    private func handleClose(reason: String, code: Int) {
        let wasSetUp = isSetUp
        Log.info("gemini: closed code \(code), set up \(wasSetUp), by us \(closedByUs): \(reason)")
        task = nil
        isSetUp = false
        if closedByUs { return }
        // A connection that lived a while was healthy; start the retry count over.
        if let setupAt, Date().timeIntervalSince(setupAt) > 60 { reconnects = 0 }
        // The server refusing the setup (invalid argument / policy) means the handle is stale.
        // A network error (no close code) keeps it: the next retry may well get through.
        if !wasSetUp, code == 1007 || code == 1008 { resumeHandle = nil }
        // Reconnect into the same conversation when the server resets the socket.
        if resumeHandle != nil, reconnects < 4 {
            reconnects += 1
            onEvent(.closed(reason: reason, willReconnect: true))
            let delay = pow(2.0, Double(reconnects - 1)) // 1, 2, 4, 8 s
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !self.closedByUs, self.task == nil else { return }
                self.connect()
            }
        } else {
            outbox.removeAll()
            onEvent(.closed(reason: reason, willReconnect: false))
        }
    }

    private func handle(_ message: [String: Any]) {
        if message["setupComplete"] != nil {
            Log.info("gemini: setup complete")
            isSetUp = true
            setupAt = Date()
            onEvent(.ready)
            let queued = outbox
            outbox.removeAll()
            queued.forEach { send($0) }
        }
        if let update = message["sessionResumptionUpdate"] as? [String: Any],
           update["resumable"] as? Bool == true,
           let handle = update["newHandle"] as? String {
            resumeHandle = handle
        }
        if message["goAway"] != nil, let old = task {
            // Open the next connection now; the old socket is about to drop.
            self.task = nil
            old.cancel(with: .normalClosure, reason: nil)
            connect()
            return
        }
        if let call = message["toolCall"] as? [String: Any],
           let functionCalls = call["functionCalls"] as? [[String: Any]] {
            Log.info("gemini: tool calls \(functionCalls.compactMap { $0["name"] as? String })")
            let calls = functionCalls.compactMap { fc -> ToolCall? in
                guard let name = fc["name"] as? String else { return nil }
                return ToolCall(id: fc["id"] as? String ?? UUID().uuidString, name: name,
                                args: fc["args"] as? [String: Any] ?? [:])
            }
            onEvent(.toolCalls(calls))
        }
        if let cancellation = message["toolCallCancellation"] as? [String: Any] {
            onEvent(.toolCancelled(cancellation["ids"] as? [String] ?? []))
        }
        if let error = message["error"] as? [String: Any] {
            Log.info("server error: \(error)")
        }
        guard let content = message["serverContent"] as? [String: Any] else { return }
        if content["interrupted"] as? Bool == true { onEvent(.interrupted) }
        if let input = (content["inputTranscription"] as? [String: Any])?["text"] as? String, !input.isEmpty {
            onEvent(.userTranscript(input))
        }
        if let output = (content["outputTranscription"] as? [String: Any])?["text"] as? String, !output.isEmpty {
            onEvent(.modelTranscript(output))
        }
        if let parts = (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] {
            for part in parts {
                if let inline = part["inlineData"] as? [String: Any],
                   let b64 = inline["data"] as? String,
                   let audio = Data(base64Encoded: b64) {
                    onEvent(.audio(audio))
                }
            }
        }
        if content["turnComplete"] as? Bool == true { onEvent(.turnComplete) }
    }
}
