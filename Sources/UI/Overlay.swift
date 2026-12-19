import AppKit
import SwiftUI

/// Something the agent drew on screen. Coordinates are global points, top-left origin.
struct Annotation: Identifiable, Equatable {
    enum Kind: Equatable { case circle, box, arrow, note }
    let id = UUID()
    var kind: Kind
    var rect: CGRect
    var from: CGPoint?
    var text: String
}

@MainActor
final class OverlayModel: ObservableObject {
    @Published var annotations: [Annotation] = []
    @Published var pointer: CGPoint?
    @Published var pointerLabel = ""
    /// The spot the mascot is working on, marked with a ring.
    @Published var target: CGPoint?
    @Published var pulse = 0
}

/// Transparent, click-through windows over every display. Drawings use global coordinates;
/// each window shows the part that falls on its screen.
@MainActor
final class OverlayController {
    let model = OverlayModel()
    private var windows: [NSWindow] = []
    private var screenObserver: NSObjectProtocol?

    func show() {
        if windows.isEmpty || windows.count != NSScreen.screens.count { rebuild() }
        windows.forEach { $0.orderFrontRegardless() }
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.windows.isEmpty else { return }
                    self.rebuild()
                    self.windows.forEach { $0.orderFrontRegardless() }
                }
            }
        }
    }

    private func rebuild() {
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        guard let main = NSScreen.screens.first else { return }
        for screen in NSScreen.screens {
            let frame = screen.frame
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            // This screen's top-left corner in global top-left points.
            let origin = CGPoint(x: frame.minX, y: main.frame.maxY - frame.maxY)
            window.contentView = NSHostingView(rootView: OverlayView(model: model, origin: origin))
            window.setFrame(frame, display: true)
            windows.append(window)
        }
    }

    func hide() {
        windows.forEach { $0.orderOut(nil) }
        model.pointer = nil
        model.target = nil
        model.annotations.removeAll()
    }

    /// When set (the mascot is on and flies), it travels to targets instead of the ghost pointer.
    /// Returns false if it can't, and the ghost pointer is used.
    var flyer: ((CGPoint, String, Double) async -> Bool)?

    /// Brings the pointer (or the mascot) to a point, then holds it there.
    func glide(to point: CGPoint, label: String = "", duration: Double) async {
        if let flyer, await flyer(point, label, duration) {
            withAnimation(.easeOut(duration: 0.15)) {
                model.pointer = nil
                model.target = point
            }
            return
        }
        withAnimation(.easeOut(duration: duration)) {
            model.target = nil
            model.pointer = point
            model.pointerLabel = label
        }
        if duration > 0 { try? await Task.sleep(for: .seconds(duration)) }
    }

    func tap() { model.pulse += 1 }

    func add(_ annotation: Annotation) {
        withAnimation(.spring(duration: 0.25)) { model.annotations.append(annotation) }
    }

    func clear() {
        withAnimation(.easeOut(duration: 0.2)) {
            model.annotations.removeAll()
            model.pointer = nil
            model.target = nil
        }
    }

    /// Removes the target ring a moment after the work is done, unless a newer one replaced it.
    func clearTarget(ifStill point: CGPoint?) {
        guard model.target == point else { return }
        withAnimation(.easeOut(duration: 0.3)) { model.target = nil }
    }
}

private struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    /// This window's screen's top-left in global points; drawings are shifted by it.
    let origin: CGPoint
    private let accent = Color(red: 0.36, green: 0.55, blue: 1.0)

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(model.annotations) { item in
                annotationView(item)
            }
            if let t = model.target {
                TargetRing(pulse: model.pulse, tint: accent)
                    .position(t)
                    .allowsHitTesting(false)
            }
            if let p = model.pointer {
                GhostPointer(label: model.pointerLabel, pulse: model.pulse, tint: accent)
                    .position(x: p.x + 60, y: p.y + 22)
                    .allowsHitTesting(false)
            }
        }
        .offset(x: -origin.x, y: -origin.y)
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func annotationView(_ item: Annotation) -> some View {
        switch item.kind {
        case .circle:
            Ellipse()
                .stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .shadow(color: accent.opacity(0.6), radius: 6)
                .frame(width: max(item.rect.width, 30) + 24, height: max(item.rect.height, 30) + 24)
                .position(x: item.rect.midX, y: item.rect.midY)
            label(item.text, at: CGPoint(x: item.rect.midX, y: item.rect.maxY + 34))
        case .box:
            RoundedRectangle(cornerRadius: 8)
                .stroke(accent, lineWidth: 3)
                .background(RoundedRectangle(cornerRadius: 8).fill(accent.opacity(0.08)))
                .frame(width: item.rect.width + 12, height: item.rect.height + 12)
                .position(x: item.rect.midX, y: item.rect.midY)
            label(item.text, at: CGPoint(x: item.rect.midX, y: item.rect.maxY + 30))
        case .arrow:
            ArrowShape(from: item.from ?? .zero, to: CGPoint(x: item.rect.midX, y: item.rect.midY))
                .stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                .shadow(color: accent.opacity(0.5), radius: 4)
            if let from = item.from { label(item.text, at: CGPoint(x: from.x, y: from.y - 26)) }
        case .note:
            label(item.text, at: CGPoint(x: item.rect.midX, y: item.rect.midY), large: true)
        }
    }

    @ViewBuilder
    private func label(_ text: String, at point: CGPoint, large: Bool = false) -> some View {
        if !text.isEmpty {
            Text(text)
                .font(.system(size: large ? 17 : 14, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Capsule().fill(accent.gradient))
                .shadow(radius: 6)
                .frame(maxWidth: 420)
                .fixedSize()
                .position(point)
        }
    }
}

private struct GhostPointer: View {
    let label: String
    let pulse: Int
    let tint: Color
    @State private var ring = false

    var body: some View {
        // Pointer tip sits at the top-left of this 120x44 box.
        ZStack(alignment: .topLeading) {
            Circle()
                .stroke(tint, lineWidth: 3)
                .frame(width: 34, height: 34)
                .scaleEffect(ring ? 1.6 : 0.4)
                .opacity(ring ? 0 : 0.9)
                .offset(x: -17, y: -17)
            Image(systemName: "cursorarrow")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(tint)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                .offset(x: -5, y: -3)
            if !label.isEmpty {
                Text(label)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(tint))
                    .fixedSize()
                    .offset(x: 22, y: 22)
            }
        }
        .frame(width: 120, height: 44, alignment: .topLeading)
        .onChange(of: pulse) {
            ring = false
            withAnimation(.easeOut(duration: 0.45)) { ring = true }
        }
    }
}

/// A small ring where the mascot is about to click, which ripples on the click.
private struct TargetRing: View {
    let pulse: Int
    let tint: Color
    @State private var ripple = false

    var body: some View {
        ZStack {
            Circle().stroke(tint, lineWidth: 2.5).frame(width: 22, height: 22)
            Circle().fill(tint).frame(width: 6, height: 6)
            Circle().stroke(tint, lineWidth: 3)
                .frame(width: 22, height: 22)
                .scaleEffect(ripple ? 2.4 : 1)
                .opacity(ripple ? 0 : 0.9)
        }
        .shadow(color: tint.opacity(0.6), radius: 4)
        .onChange(of: pulse) {
            ripple = false
            withAnimation(.easeOut(duration: 0.5)) { ripple = true }
        }
    }
}

private struct ArrowShape: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)
        let angle = atan2(to.y - from.y, to.x - from.x)
        let head: CGFloat = 16
        for delta in [CGFloat.pi * 0.85, -CGFloat.pi * 0.85] {
            path.move(to: to)
            path.addLine(to: CGPoint(x: to.x + head * cos(angle + delta), y: to.y + head * sin(angle + delta)))
        }
        return path
    }
}
