import SwiftUI

/// Main (and only) screen of the watchOS companion app.
///
/// Layout, top to bottom:
///   1. Status row — connection dot + active provider name
///   2. Transcript area — latest output (large) + latest input (small)
///   3. Record button — big circular mic / stop icon
///
/// Everything else (settings, API keys, provider switching, voice
/// engine selection, transcript history) stays on the iPhone. The
/// watch UX is deliberately glanceable + one-tap.
struct WatchContentView: View {
    @ObservedObject var sync: WatchPhoneSync

    var body: some View {
        VStack(spacing: 8) {
            statusHeader
            ScrollView {
                transcriptStack
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            recordButton
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 2)
    }

    // MARK: - Status header

    private var statusHeader: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)

            Text(sync.activeProviderName.isEmpty
                 ? sync.connectionStatus
                 : sync.activeProviderName)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Spacer()
        }
    }

    /// Translate the wire-format colour tag from the phone into a
    /// SwiftUI `Color`. Keeping the resolution local to the watch
    /// means we can adjust the colour scheme (e.g. higher-contrast
    /// for AOD) without touching the phone-side push code.
    private var statusColor: Color {
        switch sync.connectionColorTag {
        case "ok":      return .green
        case "warning": return .yellow
        case "error":   return .red
        default:        return .gray
        }
    }

    // MARK: - Transcript

    private var transcriptStack: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !sync.latestInputSegment.isEmpty {
                Text(sync.latestInputSegment)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            Text(displayedOutput)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Falls back to a friendly hint when no translation has arrived
    /// yet, so the watch face isn't blank on first launch.
    private var displayedOutput: String {
        if !sync.latestOutputSegment.isEmpty {
            return sync.latestOutputSegment
        }
        if !sync.hasActivated {
            return "Connecting to iPhone…"
        }
        if !sync.isPhoneReachable {
            return "Open the SpeechKey app on your iPhone to start a translation."
        }
        if sync.isRecording {
            return "Listening…"
        }
        return "Tap to start"
    }

    // MARK: - Record button

    private var recordButton: some View {
        Button {
            sync.sendToggleRecording()
        } label: {
            Image(systemName: sync.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(sync.isRecording ? Color.red : Color.accentColor)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        // Block taps when there's no chance the command will land —
        // the phone has to be reachable for sendMessage to succeed.
        // Exception: while ALREADY recording we allow stop attempts
        // even if reachability just flickered, since the phone may
        // be in a brief background-suspension that recovers when
        // the user taps.
        .disabled(!sync.isPhoneReachable && !sync.isRecording)
    }
}
