import SwiftUI

struct VoiceOrb: View {
    enum Mode { case rest, listening, thinking }
    let mode: Mode
    @State private var start = Date()
    var level: Double = 0
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(watchOS)
    @Environment(\.isLuminanceReduced) private var dimmed
    #else
    private let dimmed = false
    #endif

    var body: some View {
        let moving = mode != .rest && phase == .active && !dimmed && !reduceMotion
        TimelineView(.animation(minimumInterval: 1 / 24, paused: !moving)) { clock in
            let time = moving ? clock.date.timeIntervalSince(start) : 0
            OrbFrame(time: time, level: mode == .listening && moving ? level : 0,
                     thinking: mode == .thinking)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

// Draw the light and the surface together. The mic drives the outline, while
// the ribbons keep moving smoothly between meter updates.
struct OrbFrame: View {
    let time: Double
    let level: Double
    let thinking: Bool

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 200
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            draw(in: &context)
        }
    }

    private func draw(in context: inout GraphicsContext) {
        let t = time * (thinking ? 2.2 : 1.3)
        let energy = thinking ? 0.26 : max(0, min(1, level))
        let radius = 68 + energy * 11 + 2.8 * sin(2 * t)
        let cyan = Color(red: 0.12, green: 0.97, blue: 1)
        let ice = Color(red: 0.79, green: 1, blue: 0.98)
        let violet = Color(red: 0.61, green: 0.32, blue: 1)
        let blue = Color(red: 0.05, green: 0.29, blue: 1)
        let ink = Color(red: 0.025, green: 0.05, blue: 0.27)
        let rim = thinking ? violet : cyan
        let halo = Path(ellipseIn: CGRect(x: -100, y: -100, width: 200, height: 200))
        context.fill(halo, with: .radialGradient(Gradient(colors: [
            blue.opacity(0.75), rim.opacity(0.28 + energy * 0.18), .clear
        ]), center: .zero, startRadius: radius * 0.65, endRadius: 100))

        var surface = Path()
        for i in 0..<72 {
            let a = Double(i) * .pi / 36
            let ripple = 0.63 * sin(3 * a + t) + 0.27 * cos(4 * a - 1.6 * t) + 0.18 * sin(2 * a - t)
            let r = radius + (6 + 11 * energy) * ripple
            let point = CGPoint(x: r * cos(a), y: r * sin(a))
            if i == 0 { surface.move(to: point) } else { surface.addLine(to: point) }
        }
        surface.closeSubpath()

        context.fill(surface, with: .radialGradient(Gradient(colors: [
            ink, blue, violet, ice
        ]), center: CGPoint(x: 12 * sin(t), y: 7), startRadius: 10, endRadius: radius + 13))

        var pool = context
        pool.clip(to: surface)
        pool.rotate(by: .radians(thinking ? t : 0.34 * sin(t)))
        for i in 0..<3 {
            let offset = Double(i) * 2.1
            let wave = t + offset
            let height = (28 + energy * 34) * cos(wave)
            let shift = 18 * sin(wave)
            let color = [violet, blue, cyan][i]
            var layer = pool
            layer.rotate(by: .radians(offset - 0.6))
            var band = Path()
            band.move(to: CGPoint(x: -100, y: -45))
            band.addCurve(to: CGPoint(x: 100, y: 31),
                          control1: CGPoint(x: -20 + shift, y: 110 + height),
                          control2: CGPoint(x: 12 + shift, y: -104 + height))
            let edge = band
            band.addLine(to: CGPoint(x: 100, y: -110))
            band.addLine(to: CGPoint(x: -100, y: -110))
            band.closeSubpath()
            layer.fill(band, with: .linearGradient(Gradient(colors: [
                ice.opacity(0.94), color.opacity(0.96), ink.opacity(0.13)
            ]), startPoint: CGPoint(x: -22, y: -67), endPoint: CGPoint(x: 12, y: 18 + height * 0.46)))
            layer.stroke(edge, with: .linearGradient(Gradient(colors: [
                .clear, color.opacity(0.4), ice.opacity(0.86), .clear
            ]), startPoint: CGPoint(x: -75, y: 0), endPoint: CGPoint(x: 75, y: 0)), lineWidth: 1.3)
        }
        pool.fill(halo, with: .radialGradient(Gradient(colors: [
            ice.opacity(0.82), rim.opacity(0.26), .clear
        ]), center: CGPoint(x: -25 + 11 * cos(t), y: -40), startRadius: 0, endRadius: 63))
        context.stroke(surface, with: .linearGradient(Gradient(colors: [
            ice, cyan.opacity(0.24), violet.opacity(0.4), ice
        ]), startPoint: CGPoint(x: -36, y: -58), endPoint: CGPoint(x: 28, y: 72)), lineWidth: 1.6)
    }
}
