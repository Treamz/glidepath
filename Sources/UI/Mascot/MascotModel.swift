import AppKit
import SwiftUI

/// The built-in characters, drawn in code so they animate and take any colour.
enum MascotCharacter: String, CaseIterable, Identifiable, Sendable {
    case drop, cat, robot, ghost, owl, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .drop: "Drop"
        case .cat: "Cat"
        case .robot: "Robot"
        case .ghost: "Ghost"
        case .owl: "Owl"
        case .custom: "My image"
        }
    }
    var defaultTint: Color {
        switch self {
        case .drop: Color(red: 0.36, green: 0.55, blue: 1.0)
        case .cat: Color(red: 1.0, green: 0.62, blue: 0.30)
        case .robot: Color(red: 0.55, green: 0.62, blue: 0.72)
        case .ghost: Color(red: 0.93, green: 0.94, blue: 1.0)
        case .owl: Color(red: 0.62, green: 0.45, blue: 0.32)
        case .custom: .accentColor
        }
    }
}

enum MascotSize: String, CaseIterable, Identifiable, Sendable {
    case small, medium, large
    var id: String { rawValue }
    var points: CGFloat {
        switch self {
        case .small: 52
        case .medium: 68
        case .large: 92
        }
    }
    var title: String { rawValue.capitalized }
}

/// What the mascot is feeling, from the agent's status.
enum MascotMood: Equatable, Sendable {
    case idle, listening, thinking, acting, speaking, paused, error

    init(_ status: AgentStatus) {
        switch status {
        case .idle: self = .idle
        case .connecting, .thinking: self = .thinking
        case .listening: self = .listening
        case .acting: self = .acting
        case .speaking: self = .speaking
        case .paused: self = .paused
        case .error: self = .error
        }
    }

    var glow: Color {
        switch self {
        case .idle: .gray
        case .listening: .green
        case .thinking: .yellow
        case .acting: .blue
        case .speaking: .purple
        case .paused: .orange
        case .error: .red
        }
    }
}

/// Live state the mascot view draws from.
@MainActor
final class MascotModel: ObservableObject {
    @Published var character: MascotCharacter = .drop
    @Published var tint: Color = MascotCharacter.drop.defaultTint
    @Published var size: CGFloat = MascotSize.medium.points
    @Published var mood: MascotMood = .idle
    @Published var bubble = ""
    @Published var bubbleIsUser = false
    /// -1...1: which way it leans while flying.
    @Published var tilt: Double = 0
    /// Where the eyes look, -1...1 on each axis.
    @Published var look = CGVector.zero
    @Published var facingLeft = false
    @Published var customImage: NSImage?
    @Published var micLevel: Float = 0
    /// Bumped on each tap so the character can react.
    @Published var tapCount = 0
    /// Latest voice level and when it came, for the mouth.
    var speakLevel: Float = 0
    var speakAt = Date.distantPast
    @Published var showsBubble = true
}
