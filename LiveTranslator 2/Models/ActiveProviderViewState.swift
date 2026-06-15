import SwiftUI

/// Single source of truth that the UI binds to when it needs to render
/// "which provider is currently active, and how is its connection
/// doing right now?".
///
/// Why this exists:
/// ----------------
/// Before this struct, the UI was reading provider information from
/// THREE different places:
///   * `viewModel.activeProviderID` (the canonical identifier)
///   * `viewModel.apiConnectionState` (the connection state, but
///     without provider context)
///   * `viewModel.connectionHealth` (latency + quality, also no
///     provider context)
/// Plus several views derived their own labels by switching on
/// `activeProviderID` locally, leading to inconsistent strings (e.g.
/// the header would say "OpenAI" while Settings already showed iFLYTEK
/// as Active — that kind of bug).
///
/// `ActiveProviderViewState` bundles every UI-relevant fact about the
/// active provider into one immutable snapshot. The view model computes
/// it from the underlying state and exposes a single `@Published`
/// property. Any view that wants to render provider info binds to that
/// property exclusively. New consumers don't need to know which
/// individual fields to read.
struct ActiveProviderViewState: Equatable {

    let providerID: RealtimeProviderID
    let displayName: String
    /// Short label of the provider's role / pipeline. Examples:
    /// "Realtime · global default", "Pipeline · Whisper + Llama".
    let roleDescription: String
    /// Human-readable description of what's happening in the pipeline
    /// right now. Examples: "Connected · 264 ms", "Reconnecting (2)",
    /// "Session ready", "Translation unavailable".
    let connectionSummary: String
    /// The raw connection state, surfaced so colored badges can still
    /// switch on the enum directly.
    let connectionState: APIConnectionState
    let quality: ConnectionQuality
    let latencyMs: Int?
    /// True iff the active provider routes through a multi-stage
    /// pipeline (Whisper → Llama, IAT → xftrans, etc). Useful for the
    /// UI to decide whether to show pipeline-stage details.
    let isPipeline: Bool

    /// SwiftUI color for the connection-status badge — derived here so
    /// every consumer renders the same shade.
    var statusColor: Color {
        switch connectionState {
        case .connected:
            return .green
        case .connecting, .reconnecting:
            return Constants.Colors.accent
        case .invalidAPIKey, .serverUnreachable, .error:
            return .red
        case .idle, .disconnected:
            return Constants.Colors.textSecondary
        }
    }

    /// Compact one-line summary used in the header subtitle slot:
    /// e.g. "OpenAI (Realtime) · Connected · 264 ms".
    var compactSummary: String {
        "\(displayName) · \(connectionSummary)"
    }

    // MARK: - Composition

    /// Build a view-state from the underlying ground-truth properties.
    /// Centralized here so every consumer renders the same strings and
    /// colors regardless of where in the view tree it sits.
    static func compose(
        providerID: RealtimeProviderID,
        connectionState: APIConnectionState,
        health: RealtimeConnectionHealth
    ) -> ActiveProviderViewState {
        let summary = Self.connectionSummary(
            state: connectionState,
            health: health
        )
        let role: String = {
            switch providerID {
            case .openAI:           return "Realtime · global default"
            case .openAITranscribe: return "Pipeline · gpt-4o-mini-transcribe + gpt-4o-mini + iOS TTS"
            case .anthropic:        return "Pipeline · STT + Claude + TTS"
            case .gemini:           return "Realtime · global fallback"
            case .iflytek:          return "Pipeline · IAT + xftrans + iOS TTS"
            case .groq:             return "Pipeline · Whisper + Llama + iOS TTS"
            case .qwen:             return "Realtime · Qwen3.5-LiveTranslate · 18 langs"
            case .elevenLabs:       return "Voice engine · ElevenLabs TTS plugin"
            case .miniMax:          return "Voice engine · MiniMax T2A v2 plugin"
            case .deepSeek:         return "MT engine · DeepSeek chat plugin (no VPN)"
            }
        }()
        return ActiveProviderViewState(
            providerID: providerID,
            displayName: providerID.displayName,
            roleDescription: role,
            connectionSummary: summary,
            connectionState: connectionState,
            quality: health.quality,
            latencyMs: health.latencyMs,
            isPipeline: providerID.kind == .textPipeline
        )
    }

    private static func connectionSummary(
        state: APIConnectionState,
        health: RealtimeConnectionHealth
    ) -> String {
        switch state {
        case .idle:
            return "Idle"
        case .connecting:
            return "Connecting…"
        case .connected:
            if let ms = health.latencyMs {
                return "Connected · \(ms) ms"
            }
            return "Connected"
        case .reconnecting(let attempt):
            return "Reconnecting (\(attempt))"
        case .disconnected:
            return "Disconnected"
        case .invalidAPIKey:
            return "Missing credentials"
        case .serverUnreachable:
            return "Server unreachable"
        case .error(let message):
            return "Error · \(message.prefix(40))"
        }
    }
}
