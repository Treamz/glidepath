import Foundation

/// The 30 prebuilt voices Gemini Live offers. Name, gender, and a short description.
enum GeminiVoices {
    struct Voice: Identifiable, Sendable {
        let name: String
        let female: Bool
        let blurb: String
        var id: String { name }
        var label: String { "\(name) — \(blurb)" }
    }

    static let all: [Voice] = [
        .init(name: "Zephyr", female: true, blurb: "Bright and clear"),
        .init(name: "Kore", female: true, blurb: "Strong and firm"),
        .init(name: "Leda", female: true, blurb: "Youthful and energetic"),
        .init(name: "Aoede", female: true, blurb: "Relaxed and natural"),
        .init(name: "Callirhoe", female: true, blurb: "Friendly and easy-going"),
        .init(name: "Autonoe", female: true, blurb: "Bright and cheerful"),
        .init(name: "Despina", female: true, blurb: "Smooth and gentle"),
        .init(name: "Erinome", female: true, blurb: "Clear and articulate"),
        .init(name: "Laomedeia", female: true, blurb: "Positive and upbeat"),
        .init(name: "Achernar", female: true, blurb: "Soft and warm"),
        .init(name: "Gacrux", female: true, blurb: "Mature and steady"),
        .init(name: "Vindemiatrix", female: true, blurb: "Gentle and delicate"),
        .init(name: "Sulafat", female: true, blurb: "Warm and approachable"),
        .init(name: "Puck", female: false, blurb: "Upbeat and lively"),
        .init(name: "Charon", female: false, blurb: "Calm and professional"),
        .init(name: "Fenrir", female: false, blurb: "Passionate and energetic"),
        .init(name: "Orus", female: false, blurb: "Calm and firm"),
        .init(name: "Enceladus", female: false, blurb: "Soft and breathy"),
        .init(name: "Iapetus", female: false, blurb: "Clear and clean"),
        .init(name: "Umbriel", female: false, blurb: "Relaxed and easy-going"),
        .init(name: "Algieba", female: false, blurb: "Smooth and flowing"),
        .init(name: "Algenib", female: false, blurb: "Gravelly and textured"),
        .init(name: "Rasalgethi", female: false, blurb: "Professional narrator"),
        .init(name: "Alnilam", female: false, blurb: "Confident and firm"),
        .init(name: "Schedar", female: false, blurb: "Even and steady"),
        .init(name: "Pulcherrima", female: false, blurb: "Forward and enterprising"),
        .init(name: "Achird", female: false, blurb: "Friendly and kind"),
        .init(name: "Zubenelgenubi", female: false, blurb: "Casual and relaxed"),
        .init(name: "Sadachbia", female: false, blurb: "Lively and vivid"),
        .init(name: "Sadaltager", female: false, blurb: "Knowledgeable and learned"),
    ]

    static let `default` = "Puck"
}
