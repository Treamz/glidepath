import SwiftUI

/// Everything a face needs for one frame.
struct FaceState {
    var mood: MascotMood
    /// 0 open … 1 closed.
    var blink: CGFloat
    var look: CGVector
    /// 0 closed … 1 wide open.
    var mouth: CGFloat
    var time: Double
    var tint: Color
}

// MARK: - Shared parts

struct MascotEyes: View {
    let face: FaceState
    let spacing: CGFloat
    let radius: CGFloat
    var pupilColor: Color = Color(white: 0.12)

    var body: some View {
        HStack(spacing: spacing) {
            eye(flip: false)
            eye(flip: true)
        }
    }

    private var openness: CGFloat {
        let base: CGFloat = switch face.mood {
        case .listening: 1.12
        case .acting: 0.72
        case .error: 0.9
        default: 1
        }
        return max(0.08, base * (1 - face.blink))
    }

    private var look: CGVector {
        switch face.mood {
        case .thinking: CGVector(dx: 0.55, dy: -0.7)
        case .paused: .zero
        default: face.look
        }
    }

    private func eye(flip: Bool) -> some View {
        ZStack {
            if face.mood == .error {
                // Little crosses for "something went wrong".
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 0)); p.addLine(to: CGPoint(x: radius * 1.4, y: radius * 1.4))
                    p.move(to: CGPoint(x: radius * 1.4, y: 0)); p.addLine(to: CGPoint(x: 0, y: radius * 1.4))
                }
                .stroke(pupilColor, style: StrokeStyle(lineWidth: radius * 0.38, lineCap: .round))
                .frame(width: radius * 1.4, height: radius * 1.4)
            } else {
                Ellipse().fill(.white)
                    .frame(width: radius * 2, height: radius * 2 * openness)
                Circle().fill(pupilColor)
                    .frame(width: radius * 1.05, height: radius * 1.05 * min(1, openness * 1.1))
                    .offset(x: look.dx * radius * 0.45, y: look.dy * radius * 0.4 * openness)
                Circle().fill(.white.opacity(0.9))
                    .frame(width: radius * 0.34, height: radius * 0.34 * min(1, openness))
                    .offset(x: look.dx * radius * 0.45 - radius * 0.2, y: look.dy * radius * 0.4 * openness - radius * 0.22)
            }
            if face.mood == .acting || face.mood == .error {
                // Brows: determined, or worried.
                Capsule().fill(pupilColor)
                    .frame(width: radius * 1.6, height: radius * 0.32)
                    .rotationEffect(.degrees((face.mood == .acting ? 14 : -16) * (flip ? -1 : 1)))
                    .offset(y: -radius * 1.25)
            }
        }
        .frame(width: radius * 2, height: radius * 2)
    }
}

struct MascotMouth: View {
    let face: FaceState
    let width: CGFloat
    var color: Color = Color(white: 0.15)

    var body: some View {
        Group {
            if face.mouth > 0.06 {
                ZStack {
                    Ellipse().fill(color)
                    Ellipse().fill(Color(red: 0.95, green: 0.45, blue: 0.5))
                        .frame(width: width * 0.45, height: width * 0.22 * face.mouth)
                        .offset(y: width * 0.12 * face.mouth)
                }
                .frame(width: width * (0.55 + 0.2 * face.mouth), height: max(3, width * 0.55 * face.mouth))
            } else {
                switch face.mood {
                case .error:
                    Wave().stroke(color, style: StrokeStyle(lineWidth: width * 0.1, lineCap: .round))
                        .frame(width: width * 0.8, height: width * 0.2)
                case .thinking:
                    Circle().stroke(color, lineWidth: width * 0.09)
                        .frame(width: width * 0.24, height: width * 0.24)
                        .offset(x: width * 0.18)
                case .acting:
                    Capsule().fill(color).frame(width: width * 0.45, height: width * 0.1)
                default:
                    Smile().stroke(color, style: StrokeStyle(lineWidth: width * 0.1, lineCap: .round))
                        .frame(width: width * 0.7, height: width * 0.3)
                }
            }
        }
        .frame(width: width, height: width * 0.6)
    }
}

private struct Smile: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.midX, y: r.maxY * 1.6))
        return p
    }
}

private struct Wave: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.midY))
        let step = r.width / 4
        for i in 0..<4 {
            let x = r.minX + step * CGFloat(i)
            p.addQuadCurve(to: CGPoint(x: x + step, y: r.midY),
                           control: CGPoint(x: x + step / 2, y: i % 2 == 0 ? r.minY : r.maxY))
        }
        return p
    }
}

struct Cheeks: View {
    let width: CGFloat
    var body: some View {
        HStack(spacing: width * 0.55) {
            Circle().fill(Color.pink.opacity(0.35)).frame(width: width * 0.16)
            Circle().fill(Color.pink.opacity(0.35)).frame(width: width * 0.16)
        }
    }
}

// MARK: - Characters

/// A soft, wobbling drop of colour.
struct DropCharacter: View {
    let face: FaceState
    let size: CGFloat

    var body: some View {
        ZStack {
            BlobShape(time: face.time, wobble: face.mood == .speaking ? 0.05 : 0.025)
                .fill(LinearGradient(colors: [face.tint.opacity(0.75), face.tint], startPoint: .top, endPoint: .bottom))
                .overlay(BlobShape(time: face.time, wobble: 0.025).stroke(.white.opacity(0.25), lineWidth: 1.5))
            Ellipse().fill(.white.opacity(0.35))
                .frame(width: size * 0.2, height: size * 0.12)
                .rotationEffect(.degrees(-30))
                .offset(x: -size * 0.22, y: -size * 0.22)
            VStack(spacing: size * 0.04) {
                MascotEyes(face: face, spacing: size * 0.12, radius: size * 0.1)
                ZStack {
                    Cheeks(width: size * 0.7)
                    MascotMouth(face: face, width: size * 0.24)
                }
            }
            .offset(y: size * 0.06)
        }
        .frame(width: size, height: size)
    }
}

struct BlobShape: Shape {
    let time: Double
    let wobble: Double

    func path(in r: CGRect) -> Path {
        var p = Path()
        let n = 64
        let c = CGPoint(x: r.midX, y: r.midY + r.height * 0.04)
        for i in 0...n {
            let a = Double(i) / Double(n) * 2 * .pi
            // Slightly pointed top like a drop, wobbling a little.
            let drop = 1 + 0.18 * max(0, -sin(a)) * pow(abs(cos(a / 2 + .pi / 2)), 6)
            let w = 1 + wobble * sin(a * 3 + time * 2.4) + wobble * 0.6 * sin(a * 5 - time * 1.7)
            let rx = r.width * 0.46 * w
            let ry = r.height * 0.44 * w * drop
            let pt = CGPoint(x: c.x + cos(a) * rx, y: c.y + sin(a) * ry)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

struct CatCharacter: View {
    let face: FaceState
    let size: CGFloat

    var body: some View {
        let ear = face.mood == .listening ? -8.0 : 0
        ZStack {
            HStack(spacing: size * 0.28) {
                Ear(tint: face.tint).rotationEffect(.degrees(-12 + ear))
                Ear(tint: face.tint).rotationEffect(.degrees(12 - ear))
            }
            .frame(width: size * 0.9, height: size * 0.34)
            .offset(y: -size * 0.3)
            Ellipse().fill(LinearGradient(colors: [face.tint.opacity(0.85), face.tint], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.9, height: size * 0.76)
                .offset(y: size * 0.06)
            Ellipse().fill(.white.opacity(0.55))
                .frame(width: size * 0.42, height: size * 0.28)
                .offset(y: size * 0.24)
            VStack(spacing: size * 0.03) {
                MascotEyes(face: face, spacing: size * 0.16, radius: size * 0.095)
                Triangle().fill(Color.pink).frame(width: size * 0.08, height: size * 0.05).rotationEffect(.degrees(180))
                MascotMouth(face: face, width: size * 0.2)
            }
            .offset(y: size * 0.08)
            Whiskers(size: size).offset(y: size * 0.18)
        }
        .frame(width: size, height: size)
    }

    private struct Ear: View {
        let tint: Color
        var body: some View {
            ZStack {
                Triangle().fill(tint)
                Triangle().fill(Color.pink.opacity(0.55)).scaleEffect(0.55).offset(y: 3)
            }
        }
    }

    private struct Whiskers: View {
        let size: CGFloat
        var body: some View {
            Path { p in
                for side in [-1.0, 1.0] {
                    for dy in [-0.03, 0.03] {
                        p.move(to: CGPoint(x: size / 2 + side * size * 0.2, y: size / 2))
                        p.addLine(to: CGPoint(x: size / 2 + side * size * 0.46, y: size / 2 + dy * size))
                    }
                }
            }
            .stroke(Color(white: 0.2).opacity(0.6), lineWidth: 1.2)
            .frame(width: size, height: size)
        }
    }
}

struct RobotCharacter: View {
    let face: FaceState
    let size: CGFloat

    var body: some View {
        let light = face.mood.glow
        ZStack {
            // Antenna with a light that shows the mood.
            VStack(spacing: 0) {
                Circle().fill(light)
                    .frame(width: size * 0.12)
                    .shadow(color: light, radius: 6 + 3 * sin(face.time * 4))
                Rectangle().fill(Color(white: 0.35)).frame(width: 2.5, height: size * 0.14)
            }
            .offset(y: -size * 0.42)
            RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
                .fill(LinearGradient(colors: [face.tint.opacity(0.8), face.tint], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.86, height: size * 0.7)
                .overlay(RoundedRectangle(cornerRadius: size * 0.2, style: .continuous).stroke(.white.opacity(0.3), lineWidth: 1.5)
                    .frame(width: size * 0.86, height: size * 0.7))
                .offset(y: size * 0.05)
            // Visor with glowing eyes.
            RoundedRectangle(cornerRadius: size * 0.12, style: .continuous)
                .fill(Color(white: 0.1))
                .frame(width: size * 0.68, height: size * 0.38)
                .offset(y: size * 0.01)
            HStack(spacing: size * 0.16) {
                screenEye
                screenEye
            }
            .offset(x: face.look.dx * size * 0.04, y: size * 0.0 + face.look.dy * size * 0.02)
            // Mouth as a little equalizer while talking.
            HStack(spacing: size * 0.025) {
                ForEach(0..<5, id: \.self) { i in
                    Capsule().fill(Color.cyan.opacity(0.85))
                        .frame(width: size * 0.035,
                               height: size * (0.025 + 0.11 * face.mouth * CGFloat(0.5 + 0.5 * sin(face.time * 18 + Double(i) * 1.3))))
                }
            }
            .frame(height: size * 0.14)
            .offset(y: size * 0.27)
            HStack(spacing: size * 0.92) {
                Circle().fill(Color(white: 0.4)).frame(width: size * 0.1)
                Circle().fill(Color(white: 0.4)).frame(width: size * 0.1)
            }
            .offset(y: size * 0.05)
        }
        .frame(width: size, height: size)
    }

    private var screenEye: some View {
        let open = max(0.12, 1 - face.blink) * (face.mood == .acting ? 0.6 : 1)
        return Group {
            if face.mood == .error {
                Text("×").font(.system(size: size * 0.18, weight: .black)).foregroundStyle(Color.red)
            } else {
                RoundedRectangle(cornerRadius: size * 0.03)
                    .fill(Color.cyan)
                    .shadow(color: .cyan, radius: 4)
                    .frame(width: size * 0.12, height: size * 0.14 * open)
            }
        }
        .frame(width: size * 0.14, height: size * 0.16)
    }
}

struct GhostCharacter: View {
    let face: FaceState
    let size: CGFloat

    var body: some View {
        ZStack {
            GhostShape(time: face.time)
                .fill(LinearGradient(colors: [face.tint, face.tint.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                .shadow(color: face.tint.opacity(0.6), radius: 8)
                .frame(width: size * 0.82, height: size * 0.92)
            VStack(spacing: size * 0.04) {
                MascotEyes(face: face, spacing: size * 0.13, radius: size * 0.085, pupilColor: Color(white: 0.15))
                ZStack {
                    Cheeks(width: size * 0.6)
                    MascotMouth(face: face, width: size * 0.2)
                }
            }
            .offset(y: -size * 0.04)
        }
        .frame(width: size, height: size)
    }
}

struct GhostShape: Shape {
    let time: Double
    func path(in r: CGRect) -> Path {
        var p = Path()
        let top = r.width / 2
        p.move(to: CGPoint(x: r.minX, y: r.minY + top))
        p.addArc(center: CGPoint(x: r.midX, y: r.minY + top), radius: top, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - r.height * 0.1))
        // Wavy hem that ripples.
        let waves = 4
        let step = r.width / CGFloat(waves)
        for i in 0..<waves {
            let x0 = r.maxX - step * CGFloat(i)
            let lift = CGFloat(sin(time * 3 + Double(i))) * r.height * 0.03
            p.addQuadCurve(to: CGPoint(x: x0 - step, y: r.maxY - r.height * 0.1),
                           control: CGPoint(x: x0 - step / 2, y: r.maxY + lift))
        }
        p.closeSubpath()
        return p
    }
}

struct OwlCharacter: View {
    let face: FaceState
    let size: CGFloat

    var body: some View {
        ZStack {
            HStack(spacing: size * 0.38) {
                Triangle().fill(face.tint).frame(width: size * 0.16, height: size * 0.2).rotationEffect(.degrees(-18))
                Triangle().fill(face.tint).frame(width: size * 0.16, height: size * 0.2).rotationEffect(.degrees(18))
            }
            .offset(y: -size * 0.36)
            Ellipse().fill(LinearGradient(colors: [face.tint.opacity(0.85), face.tint], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.8, height: size * 0.86)
                .offset(y: size * 0.04)
            Ellipse().fill(Color(red: 0.98, green: 0.9, blue: 0.75))
                .frame(width: size * 0.46, height: size * 0.42)
                .offset(y: size * 0.24)
            // Wings flap a little when it works.
            HStack(spacing: size * 0.62) {
                Ellipse().fill(face.tint.opacity(0.8)).frame(width: size * 0.16, height: size * 0.4)
                    .rotationEffect(.degrees(20 + wing))
                Ellipse().fill(face.tint.opacity(0.8)).frame(width: size * 0.16, height: size * 0.4)
                    .rotationEffect(.degrees(-20 - wing))
            }
            .offset(y: size * 0.12)
            ZStack {
                HStack(spacing: size * 0.02) {
                    Circle().fill(Color(red: 1, green: 0.85, blue: 0.4)).frame(width: size * 0.3)
                    Circle().fill(Color(red: 1, green: 0.85, blue: 0.4)).frame(width: size * 0.3)
                }
                MascotEyes(face: face, spacing: size * 0.1, radius: size * 0.1)
            }
            .offset(y: -size * 0.08)
            Triangle().fill(Color.orange).frame(width: size * 0.09, height: size * 0.08).rotationEffect(.degrees(180))
                .offset(y: size * 0.07)
            if face.mouth > 0.06 {
                Ellipse().fill(Color(white: 0.2)).frame(width: size * 0.08, height: size * 0.08 * face.mouth)
                    .offset(y: size * 0.14)
            }
        }
        .frame(width: size, height: size)
    }

    private var wing: Double {
        face.mood == .acting ? 12 * sin(face.time * 14) : 3 * sin(face.time * 2)
    }
}

struct Triangle: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}
