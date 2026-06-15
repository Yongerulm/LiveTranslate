import SwiftUI

struct LiveStatusView: View {
    let translationState: TranslationActivityState
    @ObservedObject var liveAudio: LiveAudioModel
    let connectionHealth: RealtimeConnectionHealth

    var body: some View {
        HStack(spacing: 12) {
            pulsingMic

            // Left status texts: fixed width so the right side doesn't slide
            // when "Listening" turns into "Translating" or "Speaking".
            VStack(alignment: .leading, spacing: 4) {
                Text(translationText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                    .lineLimit(1)

                Text(audioText)
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .lineLimit(1)
            }
            .frame(width: 130, alignment: .leading)

            Spacer(minLength: 0)

            // Right-side stats: also fixed width so quality flipping between
            // "Excellent"/"Good"/"Reconnecting" doesn't reflow the row.
            VStack(alignment: .trailing, spacing: 4) {
                Text(connectionHealth.quality.rawValue)
                    .font(.caption.bold())
                    .foregroundColor(qualityColor)
                    .lineLimit(1)

                Text(healthDetail)
                    .font(.caption2)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            .frame(width: 96, alignment: .trailing)

            MiniWaveView(levels: liveAudio.audioLevels, isActive: liveAudio.audioActivityState == .audioDetected)
                .frame(width: 84, height: 32)
        }
        .padding(14)
        // Lock the card height so the pulsing mic + variable text content
        // can never push siblings around.
        .frame(height: 76)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(14)
    }

    private var pulsingMic: some View {
        ZStack {
            // Only animate when there's actually audio to react to. Without
            // this guard the repeating animation runs continuously even when
            // the mic is off, which keeps the run loop busy needlessly.
            Circle()
                .fill(statusColor.opacity(0.16))
                .frame(width: 44, height: 44)
                .modifier(MicPulseModifier(isPulsing: liveAudio.audioActivityState == .audioDetected))

            Image(systemName: "mic.fill")
                .font(.headline)
                .foregroundColor(statusColor)
        }
    }

    private var statusColor: Color {
        switch translationState {
        case .idle:
            return Constants.Colors.textSecondary
        case .listening:
            return Constants.Colors.accent
        case .translating:
            return .green
        case .speaking:
            return .purple
        case .error:
            return .red
        }
    }

    private var qualityColor: Color {
        switch connectionHealth.quality {
        case .excellent, .good:
            return .green
        case .degraded:
            return .yellow
        case .reconnecting:
            return Constants.Colors.accent
        case .offline:
            return Constants.Colors.textSecondary
        }
    }

    private var healthDetail: String {
        if let latency = connectionHealth.latencyMs {
            return "\(latency)ms · Q\(connectionHealth.queuedAudioChunks)"
        }
        return connectionHealth.lastEventDescription
    }

    private var translationText: String {
        switch translationState {
        case .idle:
            return "Ready"
        case .listening:
            return "Listening"
        case .translating:
            return "Translating"
        case .speaking:
            return "Speaking"
        case .error:
            return "Needs attention"
        }
    }

    private var audioText: String {
        switch liveAudio.audioActivityState {
        case .inactive:
            return "Microphone off"
        case .microphoneActive:
            return "Microphone active"
        case .audioDetected:
            return "Audio detected"
        case .noAudio:
            return "Waiting for speech"
        }
    }
}

/// Modifier that drives a single continuous pulse only when audio is detected,
/// and otherwise renders a static circle. Switching the animation off when
/// nothing is happening saves measurable CPU on idle screens.
private struct MicPulseModifier: ViewModifier {
    let isPulsing: Bool
    @State private var animate = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPulsing && animate ? 1.12 : 1.0)
            .onChange(of: isPulsing) { _, newValue in
                if newValue {
                    withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                        animate = true
                    }
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        animate = false
                    }
                }
            }
    }
}

/// Seven-bar mini waveform — the *sole* audio visualizer in the app
/// now that the duplicate one in the status bar was removed.
///
/// Refinements over the previous version:
///   * Log-scaled amplitude so quiet speech is visible but loud bursts
///     don't saturate — matches human auditory perception.
///   * Calm idle state — when no speech is detected, bars settle to a
///     slim steady baseline instead of collapsing to zero (signals
///     "listening, just nothing yet").
///   * Smoothing via SwiftUI's implicit `.animation(...)` modifier
///     bound to the `levels` array — gives an animated transition for
///     free without the anti-pattern of mutating @State from inside a
///     Canvas closure.
private struct MiniWaveView: View {
    let levels: [Float]
    let isActive: Bool

    var body: some View {
        // TimelineView drives a continuous animation at 30 fps so
        // the wave keeps flowing horizontally even when the audio
        // level hasn't changed — that's the "moving sine wave"
        // feel. Anchoring on the wall clock means SwiftUI doesn't
        // need to invalidate anything; Canvas re-renders the path
        // every frame off the current timestamp.
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            Canvas { gc, size in
                draw(context: gc, size: size, time: now)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isActive)
    }

    /// Render two overlapping sine waves into a single Canvas. The
    /// primary wave is the bright one in front; a fainter secondary
    /// wave behind it (different phase + slightly slower) adds
    /// depth and the impression of "two voices" overlapping.
    private func draw(context: GraphicsContext, size: CGSize, time: TimeInterval) {
        let midY = size.height / 2

        // Drive amplitude from the current audio level. We average
        // the recent samples to smooth out per-frame jitter — the
        // raw level array is noisy at ~12 Hz emission rate.
        let avgLevel = levels.isEmpty
            ? 0
            : levels.reduce(0, +) / Float(levels.count)
        // Even at zero audio we keep a gentle ambient amplitude so
        // the wave is always visibly alive. When the user speaks
        // it scales up to nearly the full half-height.
        let idleAmplitude: CGFloat = isActive ? size.height * 0.18 : size.height * 0.10
        let activeAmplitude: CGFloat = size.height * 0.40
        let amplitude = idleAmplitude
            + CGFloat(min(max(avgLevel * 2.5, 0), 1)) * (activeAmplitude - idleAmplitude)

        // Wave frequency in radians per pixel. Two cycles across
        // the width keeps it readable — more cycles look noisy at
        // this compact size.
        let frequency: CGFloat = (.pi * 2) * 2.0 / size.width
        // Phase advances with time → wave moves left to right.
        let primaryPhase = CGFloat(time * 2.2)
        let secondaryPhase = CGFloat(time * 1.4) + .pi * 0.5

        // Build primary wave path.
        let primaryPath = wavePath(
            in: size,
            midY: midY,
            amplitude: amplitude,
            frequency: frequency,
            phase: primaryPhase
        )
        // Secondary (echo) wave — same shape, lower amplitude,
        // offset phase. Sits behind the primary for depth.
        let secondaryPath = wavePath(
            in: size,
            midY: midY,
            amplitude: amplitude * 0.65,
            frequency: frequency * 0.85,
            phase: secondaryPhase
        )

        let strokeColor: Color = isActive
            ? Constants.Colors.accent
            : Constants.Colors.textSecondary.opacity(0.55)

        // 1. Soft glow underneath the secondary wave. Blurred copy
        //    fills the silhouette so the whole assembly feels lit.
        if isActive {
            var glow = context
            glow.addFilter(.blur(radius: 6))
            glow.stroke(
                primaryPath,
                with: .color(Constants.Colors.accent.opacity(0.55)),
                style: StrokeStyle(lineWidth: 6, lineCap: .round)
            )
        }

        // 2. Secondary wave — drawn first so the primary sits on top.
        context.stroke(
            secondaryPath,
            with: .color(strokeColor.opacity(0.35)),
            style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
        )

        // 3. Primary wave — gradient stroke for a modern look.
        //    Linear left-to-right gradient (transparent at edges,
        //    saturated in the middle) gives the wave a "fade in /
        //    fade out" feel as it scrolls.
        let mainGradient = GraphicsContext.Shading.linearGradient(
            Gradient(stops: isActive
                ? [
                    .init(color: strokeColor.opacity(0.40), location: 0.0),
                    .init(color: .white.opacity(0.95),       location: 0.25),
                    .init(color: strokeColor,                location: 0.50),
                    .init(color: .white.opacity(0.95),       location: 0.75),
                    .init(color: strokeColor.opacity(0.40), location: 1.0)
                ]
                : [
                    .init(color: strokeColor.opacity(0.20), location: 0.0),
                    .init(color: strokeColor,                location: 0.50),
                    .init(color: strokeColor.opacity(0.20), location: 1.0)
                ]),
            startPoint: .zero,
            endPoint: CGPoint(x: size.width, y: 0)
        )
        context.stroke(
            primaryPath,
            with: mainGradient,
            style: StrokeStyle(lineWidth: 3.0, lineCap: .round)
        )
    }

    /// Generate a single smooth sine-wave path sampled at 1pt
    /// resolution — fine enough to read as a continuous curve at
    /// any practical Canvas size while staying cheap to draw.
    private func wavePath(in size: CGSize,
                          midY: CGFloat,
                          amplitude: CGFloat,
                          frequency: CGFloat,
                          phase: CGFloat) -> Path {
        var path = Path()
        let step: CGFloat = 1.0
        var x: CGFloat = 0
        while x <= size.width {
            // Envelope tapering toward the edges keeps the wave from
            // touching the bounding box hard. Reads as a focused
            // burst centred in the strip.
            let envelopeT = (x / size.width) * 2.0 - 1.0
            let envelope = max(0, cos(envelopeT * .pi / 2))
            let y = midY + amplitude * envelope * sin(x * frequency + phase)
            if x == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
            x += step
        }
        return path
    }

}
