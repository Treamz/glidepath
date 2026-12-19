import AppKit
import SwiftUI

/// The mascot with its speech bubble, animated every frame.
struct MascotView: View {
    @ObservedObject var model: MascotModel
    var onTap: () -> Void = {}
    var onDrag: (CGSize) -> Void = { _ in }
    var onDragEnd: () -> Void = {}

    /// Height reserved above the character for the bubble.
    static let bubbleHeight: CGFloat = 78
    static let width: CGFloat = 300

    var body: some View {
        VStack(spacing: 4) {
            bubble
                .frame(width: Self.width - 20, height: Self.bubbleHeight, alignment: .bottom)
            TimelineView(.animation) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                character(at: t)
            }
            .frame(width: model.size * 1.5, height: model.size * 1.5)
            .contentShape(Circle().scale(0.75))
            .onTapGesture { onTap() }
            .gesture(DragGesture(minimumDistance: 4)
                .onChanged { onDrag($0.translation) }
                .onEnded { _ in onDragEnd() })
            .help("Glidepath: click for controls, drag to move")
            Spacer(minLength: 0)
        }
        .frame(width: Self.width)
    }

    // MARK: Character

    @ViewBuilder
    private func character(at t: Double) -> some View {
        let face = faceState(at: t)
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let bob = still ? 0 : sin(t * 2.1) * model.size * 0.04
        ZStack {
            // Mood glow under the character.
            Circle()
                .fill(RadialGradient(colors: [model.mood.glow.opacity(0.35), .clear], center: .center,
                                     startRadius: 0, endRadius: model.size * 0.75))
                .frame(width: model.size * 1.45, height: model.size * 1.45)
                .opacity(model.mood == .idle ? 0.3 : 0.9)
            if model.mood == .listening { listeningWaves(t) }
            Group {
                switch model.character {
                case .drop: DropCharacter(face: face, size: model.size)
                case .cat: CatCharacter(face: face, size: model.size)
                case .robot: RobotCharacter(face: face, size: model.size)
                case .ghost: GhostCharacter(face: face, size: model.size)
                case .owl: OwlCharacter(face: face, size: model.size)
                case .custom: customCharacter(t)
                }
            }
            .scaleEffect(x: model.facingLeft ? -1 : 1, y: 1)
            .scaleEffect(squash(t))
            .rotationEffect(.degrees(model.tilt * 18))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 4)
            if model.mood == .thinking { thinkingDots(t) }
            if model.mood == .paused { badge("hand.raised.fill", .orange) }
            if model.mood == .error { badge("exclamationmark", .red) }
        }
        .offset(y: bob)
    }

    /// A quick squash on tap, and a gentle breath otherwise.
    private func squash(_ t: Double) -> CGSize {
        let breath = 1 + 0.015 * sin(t * 2.1 + 1)
        return CGSize(width: breath, height: 2 - breath)
    }

    private func faceState(at t: Double) -> FaceState {
        // Blink every few seconds, quickly.
        let cycle = t.truncatingRemainder(dividingBy: 3.7)
        let blink: CGFloat = cycle < 0.12 ? CGFloat(sin(cycle / 0.12 * .pi)) : 0
        // Mouth follows the voice level, fading over ~0.25 s, with a little chatter.
        var mouth: CGFloat = 0
        if model.mood == .speaking {
            let age = Date().timeIntervalSince(model.speakAt)
            let level = CGFloat(model.speakLevel) * CGFloat(max(0, 1 - age / 0.25))
            mouth = min(1, max(0.15, level * 2.4) * CGFloat(0.65 + 0.35 * abs(sin(t * 13))))
        }
        return FaceState(mood: model.mood, blink: blink, look: model.look, mouth: mouth, time: t, tint: model.tint)
    }

    private func listeningWaves(_ t: Double) -> some View {
        let level = CGFloat(model.micLevel)
        return ZStack {
            ForEach(0..<2, id: \.self) { i in
                Circle()
                    .stroke(Color.green.opacity(0.5 - Double(i) * 0.2), lineWidth: 2)
                    .frame(width: model.size * (1.05 + 0.25 * CGFloat(i) + 0.35 * level),
                           height: model.size * (1.05 + 0.25 * CGFloat(i) + 0.35 * level))
            }
        }
        .animation(.easeOut(duration: 0.12), value: level)
    }

    private func thinkingDots(_ t: Double) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { i in
                Circle().fill(Color.white)
                    .frame(width: 6, height: 6)
                    .opacity(0.35 + 0.65 * max(0, sin(t * 5 - Double(i) * 0.8)))
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.55)))
        .offset(x: model.size * 0.45, y: -model.size * 0.55)
    }

    private func badge(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: model.size * 0.16, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: model.size * 0.3, height: model.size * 0.3)
            .background(Circle().fill(color))
            .offset(x: model.size * 0.42, y: -model.size * 0.42)
    }

    @ViewBuilder
    private func customCharacter(_ t: Double) -> some View {
        if let image = model.customImage {
            AnimatedImage(image: image)
                .frame(width: model.size, height: model.size)
                .clipShape(RoundedRectangle(cornerRadius: model.size * 0.22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: model.size * 0.22, style: .continuous)
                    .stroke(model.mood.glow.opacity(0.8), lineWidth: 2.5))
                // Bounce a little while talking, since a picture has no mouth.
                .scaleEffect(model.mood == .speaking ? 1 + 0.04 * abs(sin(t * 12)) : 1)
        } else {
            DropCharacter(face: faceState(at: t), size: model.size)
        }
    }

    // MARK: Bubble

    @ViewBuilder
    private var bubble: some View {
        if model.showsBubble, !model.bubble.isEmpty {
            Text(model.bubble)
                .font(.system(size: 12.5, weight: model.bubbleIsUser ? .regular : .medium, design: .rounded))
                .italic(model.bubbleIsUser)
                .foregroundStyle(model.bubbleIsUser ? Color.secondary : Color.primary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.regularMaterial)
                        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
                )
                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
        }
    }
}

/// Shows PNG, JPEG or an animated GIF (SwiftUI's Image does not animate GIFs).
struct AnimatedImage: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        view.image = image
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
    }
}
