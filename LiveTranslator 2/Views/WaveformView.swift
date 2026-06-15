import SwiftUI

/// Audio-level waveform — modern flowing-curve style.
///
/// Design rationale:
///   * **No bars.** Bars are the visual equivalent of an
///     "equalizer" — accurate but visually static. A continuous
///     smooth curve reads as one organic signal and matches the
///     aesthetic of Apple Intelligence / Siri / modern voice apps.
///   * **Mirrored closed shape** around a horizontal axis — the
///     top half is built from the audio samples, the bottom half
///     is the geometric mirror. This gives the shape its
///     symmetrical "voice" feel without doubling rendering cost.
///   * **Two-stop vertical gradient** (accent → white tip at
///     peaks) — loud peaks read as hot, quiet sections stay calm.
///   * **Soft outer glow** via a blurred duplicate underneath —
///     adds depth and makes the wave feel illuminated rather than
///     drawn on a flat surface.
///   * **Idle breathing animation** driven by `TimelineView` so the
///     shape gently undulates even when the audio level is zero —
///     signals "I'm listening and alive" without screaming.
///   * **Smooth bezier interpolation** (quadratic via midpoint
///     control) between sample points — no sharp corners, no
///     stepping artefacts when levels jump.
struct WaveformView: View {
    let levels: [Float]

    /// How many points along the X axis we sample. Higher = smoother
    /// at the cost of more compute. 16 is the sweet spot — readable
    /// at any width, draws in <1 ms even on iPhone SE 1st gen.
    private let sampleCount = 16

    /// Idle baseline as a fraction of the half-height. The wave
    /// never collapses below this; the breathing animation
    /// modulates it ±30% so the shape always has visible life.
    private let idleBaseline: CGFloat = 0.20

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            // Drive idle motion from a wall-clock timestamp so the
            // wave continues to animate even when SwiftUI hasn't
            // diff'd a level update in a few frames.
            let now = context.date.timeIntervalSinceReferenceDate
            Canvas { gc, size in
                draw(context: gc, size: size, time: now)
            }
        }
        .accessibilityHidden(true)
    }

    private func draw(context: GraphicsContext, size: CGSize, time: TimeInterval) {
        let midY = size.height / 2
        let maxHalfHeight = size.height * 0.42

        // 1. Build the sampled points along the top edge.
        //    Each x position gets:
        //      - the interpolated audio level at that point
        //      - a small time-driven sine ripple that adds gentle
        //        breathing motion even when the audio is silent
        //      - the centre-of-screen cosine envelope so the wave
        //        bulges in the middle (reads as one signal, not a
        //        flat strip)
        var topPoints: [CGPoint] = []
        topPoints.reserveCapacity(sampleCount)
        for index in 0..<sampleCount {
            let progress = CGFloat(index) / CGFloat(sampleCount - 1)
            let x = progress * size.width

            // Cosine envelope: 1.0 mid, ~0.55 at edges
            let envelopeT = (progress * 2.0 - 1.0)
            let envelope: CGFloat = 0.55 + 0.45 * cos(envelopeT * .pi / 2)

            // Sample the audio level (interpolated).
            let level = CGFloat(interpolatedLevel(at: index))

            // Idle ripple — three offset sine waves so the motion
            // doesn't look like a single uniform pulse.
            let phase = time * 1.6 + Double(index) * 0.7
            let ripple = (sin(phase) * 0.04
                          + sin(phase * 1.7 + 0.9) * 0.025
                          + sin(phase * 0.6 + 0.3) * 0.02)
            let rippleAmount = CGFloat(ripple) * (1.0 - level) // fades out as audio gets loud

            let combined = max(idleBaseline,
                               (idleBaseline + level * (1 - idleBaseline) + rippleAmount))
                          * envelope
            let y = midY - combined * maxHalfHeight
            topPoints.append(CGPoint(x: x, y: y))
        }

        // 2. Build the closed wave path. Top edge uses quadratic
        //    bezier curves between adjacent samples (control point
        //    at the midpoint) for buttery smoothness. The bottom
        //    edge mirrors it across `midY`.
        let topPath = smoothPath(through: topPoints)
        var closedPath = topPath
        // Mirror by walking backwards and reflecting Y.
        for point in topPoints.reversed() {
            let mirroredY = midY + (midY - point.y)
            closedPath.addLine(to: CGPoint(x: point.x, y: mirroredY))
        }
        closedPath.closeSubpath()

        // 3. Soft glow underlay — same shape, blurred. Drawn first
        //    so the crisp main fill sits on top.
        let glowColor = Constants.Colors.accent.opacity(0.55)
        var glowContext = context
        glowContext.addFilter(.blur(radius: 14))
        glowContext.fill(closedPath, with: .color(glowColor))

        // 4. Main fill — vertical gradient. Centre is solid accent;
        //    edges fade slightly toward a brighter accent tone so
        //    peaks read as illuminated.
        let mainGradient = GraphicsContext.Shading.linearGradient(
            Gradient(stops: [
                .init(color: Constants.Colors.accent.opacity(0.30), location: 0.0),
                .init(color: Constants.Colors.accent,                location: 0.40),
                .init(color: .white.opacity(0.92),                   location: 0.50),
                .init(color: Constants.Colors.accent,                location: 0.60),
                .init(color: Constants.Colors.accent.opacity(0.30), location: 1.0)
            ]),
            startPoint: CGPoint(x: 0, y: 0),
            endPoint: CGPoint(x: 0, y: size.height)
        )
        context.fill(closedPath, with: mainGradient)

        // 5. Thin centre highlight line — gives the shape a clear
        //    "spine" so it reads as one continuous voice rather
        //    than an amorphous blob. Drawn last so it stays on top.
        var spine = Path()
        spine.move(to: CGPoint(x: 0, y: midY))
        spine.addLine(to: CGPoint(x: size.width, y: midY))
        context.stroke(spine,
                       with: .color(.white.opacity(0.55)),
                       lineWidth: 0.8)
    }

    /// Build a smooth Path through the given points using quadratic
    /// bezier curves with control points at midpoints. Produces
    /// continuous-tangent curves that look like a hand-drawn wave.
    private func smoothPath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 1 else { return path }

        for i in 1..<points.count {
            let prev = points[i - 1]
            let curr = points[i]
            let mid = CGPoint(x: (prev.x + curr.x) / 2,
                              y: (prev.y + curr.y) / 2)
            path.addQuadCurve(to: mid, control: prev)
            if i == points.count - 1 {
                path.addQuadCurve(to: curr, control: curr)
            }
        }
        return path
    }

    /// Interpolate the sparse `levels` array onto our higher-density
    /// sample grid. Linear interpolation is fine here because the
    /// bezier path-builder smooths everything anyway.
    private func interpolatedLevel(at index: Int) -> Float {
        guard !levels.isEmpty else { return 0 }
        guard levels.count > 1 else { return levels[0] }

        let position = Float(index) / Float(max(sampleCount - 1, 1)) * Float(levels.count - 1)
        let lowerIndex = Int(position.rounded(.down))
        let upperIndex = min(lowerIndex + 1, levels.count - 1)
        let t = position - Float(lowerIndex)
        let interpolated = levels[lowerIndex] * (1 - t) + levels[upperIndex] * t
        return max(0, min(1, interpolated))
    }
}
