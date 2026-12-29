import SwiftUI

/// The opening animation: a light arcs over the NuviOS name, bringing up each
/// letter as it passes, and lands as the play mark.
///
/// The app is built underneath while this plays, so the splash covers the
/// launch work rather than adding to it. If the backend is slow, the finished
/// logo holds, with a glint running along the arc, until there is something to
/// show.
struct SplashView: View {
    /// True once the app is mounted underneath and can be revealed.
    let isReady: Bool
    let onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?
    @State private var exitStart: Date?

    var body: some View {
        TimelineView(.animation) { timeline in
            SplashFrame(
                time: start.map { timeline.date.timeIntervalSince($0) } ?? 0,
                exitTime: exitStart.map { timeline.date.timeIntervalSince($0) },
                reduceMotion: reduceMotion
            )
        }
        .ignoresSafeArea()
        .accessibilityElement()
        .accessibilityLabel("NuviOS")
        .onAppear { if start == nil { start = .now } }
        .task(id: isReady) {
            guard isReady else { return }
            // Never cut the intro short, and give the freshly mounted shell a
            // moment to lay out so the fade doesn't stutter.
            let elapsed = start.map { Date.now.timeIntervalSince($0) } ?? 0
            let wait = max(SplashFrame.introLength - elapsed, 0.2)
            do {
                try await Task.sleep(for: .seconds(wait))
                exitStart = .now
                try await Task.sleep(for: .seconds(SplashFrame.exitLength))
            } catch { return }
            onFinished()
        }
    }
}

/// One frame of the splash, drawn purely from the clock.
struct SplashFrame: View {
    static let introLength: Double = 2.0
    static let exitLength: Double = 0.5

    var time: Double
    var exitTime: Double?
    var reduceMotion = false

    private static let violet = Color(.sRGB, red: 196 / 255, green: 38 / 255, blue: 1)
    private static let indigo = Color(.sRGB, red: 92 / 255, green: 10 / 255, blue: 245 / 255)
    private static let lilac = Color(.sRGB, red: 214 / 255, green: 190 / 255, blue: 1)
    private static let night = Color(.sRGB, red: 24 / 255, green: 8 / 255, blue: 66 / 255)
    private static let deep = Color(.sRGB, red: 5 / 255, green: 2 / 255, blue: 18 / 255)

    /// When the light is travelling.
    private static let sweep = (from: 0.3, to: 1.35)

    var body: some View {
        let exit = Self.easeInOut(Self.ramp(exitTime ?? 0, 0, Self.exitLength))
        Canvas { context, size in
            if reduceMotion {
                // No sweep: the finished logo fades up and away.
                draw(in: context, size: size, t: Self.introLength)
                let veil = 1 - Self.ramp(time, 0, 0.4)
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(veil)))
            } else {
                draw(in: context, size: size, t: time, zoom: 1 + 0.08 * exit)
            }
        }
        .opacity(1 - exit)
    }

    private func draw(in base: GraphicsContext, size: CGSize, t: Double, zoom: Double = 1) {
        var context = base
        let screen = Path(CGRect(origin: .zero, size: size))
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)

        // Black first, matching the system launch screen, then night falls in.
        context.fill(screen, with: .color(.black))
        var sky = context
        sky.opacity = Self.ramp(t, 0, 0.7)
        sky.fill(screen, with: .radialGradient(
            Gradient(colors: [Self.night, Self.deep]),
            center: CGPoint(x: middle.x, y: size.height * 0.46),
            startRadius: 0,
            endRadius: max(size.width, size.height) * 0.6
        ))

        // The logo drifts forward very slightly the whole time it is up.
        let drift = (0.97 + 0.03 * Self.easeOut(Self.ramp(t, 0, Self.introLength))) * zoom
        context.translateBy(x: middle.x, y: middle.y)
        context.scaleBy(x: drift, y: drift)

        // From here the origin is the middle of the screen. The name fills a
        // set share of the width, capped so it stays a logo on a television.
        let wordSize = min(size.width * 0.155, size.height * 0.2)
        let letters = "NuviOS".map {
            context.resolve(
                Text(String($0))
                    .font(.system(size: wordSize, weight: .heavy))
                    .foregroundStyle(.linearGradient(
                        colors: [.white, Self.lilac],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
            )
        }
        let widths = letters.map { $0.measure(in: CGSize(width: 10_000, height: 10_000)).width }
        let markRadius = wordSize * 0.36
        let markGap = wordSize * 0.16
        let nameWidth = widths.reduce(0, +)
        let total = nameWidth + markGap + markRadius * 1.5
        let left = -total / 2
        // A triangle's centroid sits half a radius in from its flat side.
        let mark = CGPoint(x: left + nameWidth + markGap + markRadius / 2, y: 0)

        // The arc: up from below the N, over the name, down onto the mark.
        let rise = wordSize * 1.25
        let endAngle = 24.0 * .pi / 180
        let startAngle = 188.0 * .pi / 180
        let reachX = mark.x / cos(endAngle)
        let arcY = mark.y - markRadius * 0.95 + rise * sin(endAngle)
        func arc(_ p: Double, widened: Double = 0) -> CGPoint {
            let angle = startAngle + (endAngle - startAngle) * p
            return CGPoint(
                x: (reachX + widened) * cos(angle),
                y: arcY - (rise + widened) * sin(angle)
            )
        }

        let p = Self.easeInOut(Self.ramp(t, Self.sweep.from, Self.sweep.to))
        let light = arc(p)
        let landed = Self.ramp(t, Self.sweep.to - 0.08, Self.sweep.to + 0.4)

        // A bloom behind the name that swells as the light lands.
        glow(in: context, at: .zero, radius: total * 0.62, color: Self.indigo,
             opacity: 0.38 * Self.ramp(t, 0.4, 1.4))
        glow(in: context, at: mark, radius: wordSize * 1.5, color: Self.violet,
             opacity: 0.5 * landed * (1 - 0.45 * Self.ramp(t, 1.45, 2)))

        // Each letter comes up as the light goes over it.
        var x = left
        for (index, letter) in letters.enumerated() {
            let passed = Self.ramp(light.x, x - widths[index] * 0.3, x + widths[index] * 1.3)
            let shown = p > 0 ? Self.easeInOut(passed) : 0
            if shown > 0 {
                var layer = context
                layer.opacity = shown
                layer.draw(letter, at: CGPoint(x: x, y: wordSize * 0.08 * (1 - shown)), anchor: .leading)
            }
            x += widths[index]
        }

        // The trail: a sliver that starts at nothing, fattens towards the
        // light, and tapers again where it meets the mark.
        if p > 0.01 {
            func sliver(_ thickness: Double) -> Path {
                let steps = 72
                func half(_ s: Double) -> Double {
                    thickness * pow(s, 0.8) * pow(max(1 - s, 0), 0.35)
                }
                var path = Path()
                for step in 0...steps {
                    let s = Double(step) / Double(steps)
                    let point = arc(s * p, widened: half(s))
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                for step in (0...steps).reversed() {
                    let s = Double(step) / Double(steps)
                    path.addLine(to: arc(s * p, widened: -half(s)))
                }
                path.closeSubpath()
                return path
            }
            func trail(_ color: Color, _ opacity: Double) -> GraphicsContext.Shading {
                .linearGradient(
                    Gradient(colors: [color.opacity(0), color.opacity(opacity)]),
                    startPoint: arc(0),
                    endPoint: CGPoint(x: max(light.x, arc(0).x + 1), y: arc(0).y)
                )
            }
            // Stacked soft slivers stand in for a blur, which is costly at 4K.
            for layer in 1...5 {
                context.fill(sliver(wordSize * 0.035 * Double(layer)), with: trail(Self.violet, 0.10))
            }
            context.fill(sliver(wordSize * 0.022), with: trail(.white, 1))
        }

        // The mark unfolds from the point where the light lands.
        if landed > 0 {
            let scale = Self.spring(landed) * markRadius
            var ring = Self.triangle(radius: scale, corner: scale * 0.21)
            ring.addPath(Self.triangle(radius: scale * 0.46, corner: scale * 0.095))
            context.fill(
                ring.applying(CGAffineTransform(translationX: mark.x, y: mark.y)),
                with: .linearGradient(
                    Gradient(colors: [.white, Self.lilac]),
                    startPoint: CGPoint(x: 0, y: mark.y - markRadius),
                    endPoint: CGPoint(x: 0, y: mark.y + markRadius)
                ),
                style: FillStyle(eoFill: true)
            )
        }

        // The light itself: it flares on landing and burns out.
        let burn = Self.ramp(t, Self.sweep.from - 0.1, Self.sweep.from + 0.15)
            * (1 - Self.ramp(t, Self.sweep.to + 0.05, Self.sweep.to + 0.5))
        let flare = 1 + 1.1 * sin(.pi * Self.ramp(t, Self.sweep.to - 0.1, Self.sweep.to + 0.4))
        spark(in: context, at: light, size: wordSize * 0.5 * flare, opacity: burn)

        // Still waiting on the backend: a glint runs the arc now and then.
        let waited = t - Self.introLength - 0.4
        if waited > 0 {
            let q = waited.truncatingRemainder(dividingBy: 2.4) / 1.4
            if q < 1 {
                spark(in: context, at: arc(Self.easeInOut(q)), size: wordSize * 0.32, opacity: 0.8 * sin(.pi * q))
            }
        }
    }

    private func spark(in context: GraphicsContext, at point: CGPoint, size: Double, opacity: Double) {
        guard opacity > 0 else { return }
        glow(in: context, at: point, radius: size * 1.6, color: Self.violet, opacity: 0.55 * opacity)
        glow(in: context, at: point, radius: size * 0.6, color: .white, opacity: opacity)
    }

    private func glow(in context: GraphicsContext, at point: CGPoint, radius: Double, color: Color, opacity: Double) {
        guard opacity > 0, radius > 0 else { return }
        // Extra stops ease the falloff, so no edge shows on a dark screen.
        let stops = (0...8).map { step -> Gradient.Stop in
            let s = Double(step) / 8
            return .init(color: color.opacity(opacity * pow(1 - s, 2.2)), location: s)
        }
        context.fill(
            Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
            with: .radialGradient(Gradient(stops: stops), center: point, startRadius: 0, endRadius: radius)
        )
    }

    /// A right-pointing triangle about its centroid. `radius` is where the
    /// points would be if they were sharp.
    private static func triangle(radius: Double, corner: Double) -> Path {
        let points = (0..<3).map { index -> CGPoint in
            let angle = Double(index) * 2 * .pi / 3
            return CGPoint(x: radius * cos(angle), y: radius * sin(angle))
        }
        var path = Path()
        path.move(to: CGPoint(x: (points[2].x + points[0].x) / 2, y: (points[2].y + points[0].y) / 2))
        for index in 0..<3 {
            path.addArc(tangent1End: points[index], tangent2End: points[(index + 1) % 3], radius: corner)
        }
        path.closeSubpath()
        return path
    }

    // MARK: Timing

    /// 0 before `from`, 1 after `to`, straight in between.
    private static func ramp(_ t: Double, _ from: Double, _ to: Double) -> Double {
        min(max((t - from) / (to - from), 0), 1)
    }

    private static func easeOut(_ p: Double) -> Double { 1 - pow(1 - p, 3) }
    private static func easeInOut(_ p: Double) -> Double { p * p * (3 - 2 * p) }

    /// Overshoots by about a tenth, then settles on exactly 1.
    private static func spring(_ p: Double) -> Double {
        let q = p - 1
        return p <= 0 ? 0 : 1 + 2.7 * q * q * q + 1.7 * q * q
    }
}
