import SwiftUI

/// A row of live previews to choose the character from.
struct MascotPicker: View {
    @ObservedObject var settings: Settings

    var body: some View {
        HStack(spacing: 10) {
            ForEach(MascotCharacter.allCases.filter { $0 != .custom || settings.loadCustomMascotImage() != nil }) { character in
                Button {
                    if settings.mascotCharacter != character, character != .custom {
                        settings.mascotTint = character.defaultTint
                    }
                    settings.mascotCharacter = character
                } label: {
                    VStack(spacing: 4) {
                        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                            preview(character, t: context.date.timeIntervalSinceReferenceDate)
                        }
                        .frame(width: 52, height: 52)
                        Text(character.title).font(.caption2)
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 10)
                        .fill(settings.mascotCharacter == character ? Color.accentColor.opacity(0.18) : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(settings.mascotCharacter == character ? Color.accentColor : Color.clear, lineWidth: 1.5))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func preview(_ character: MascotCharacter, t: Double) -> some View {
        let tint = settings.mascotCharacter == character ? settings.mascotTint : character.defaultTint
        let cycle = t.truncatingRemainder(dividingBy: 3.7)
        let face = FaceState(mood: .idle, blink: cycle < 0.12 ? CGFloat(sin(cycle / 0.12 * .pi)) : 0,
                             look: .zero, mouth: 0, time: t, tint: tint)
        switch character {
        case .drop: DropCharacter(face: face, size: 44)
        case .cat: CatCharacter(face: face, size: 44)
        case .robot: RobotCharacter(face: face, size: 44)
        case .ghost: GhostCharacter(face: face, size: 44)
        case .owl: OwlCharacter(face: face, size: 44)
        case .custom:
            if let image = settings.loadCustomMascotImage() {
                AnimatedImage(image: image)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}
