import SwiftUI

/// Curated translation pipeline as a first-class concept.
///
/// Rather than asking the user to pick a provider AND then toggle a
/// hidden Hybrid Mode flag in a different screen, we surface the
/// common end-to-end pipelines as presets. Each preset bundles:
///   * The primary `RealtimeProviderID`
///   * Whether Hybrid Mode (iFLYTEK STT + OpenAI MT) is engaged
///   * A clear use-case description + cost tier
///   * Required credentials list
///
/// This is the user-facing answer to "which translation chain am I
/// running?" — the underlying provider machinery (separate
/// `RealtimeProviderID` cases, `HybridModeSettings` flag) stays the
/// same so we don't have to refactor every consumer.
enum PipelinePreset: String, CaseIterable, Identifiable {
    /// Single-provider premium: OpenAI Realtime end-to-end.
    case openAIRealtime
    /// Two-provider hybrid: iFLYTEK IAT for STT + OpenAI gpt-4o-mini
    /// for MT. Recommended for ZH↔EN technical meetings.
    case hybrid
    /// Budget single-provider: OpenAI Whisper transcribe +
    /// gpt-4o-mini chat translation.
    case openAICheap
    /// China-network standalone: iFLYTEK IAT + xftrans MT.
    case iflytekStandalone
    /// Groq Whisper + Llama pipeline. Fast, cheap, hidden under
    /// "Other Providers" because of weaker EN translation.
    case groq
    /// Alibaba DashScope realtime translation.
    case qwen

    var id: String { rawValue }

    // MARK: - Presentation

    var displayName: String {
        switch self {
        case .openAIRealtime:    return "OpenAI Realtime"
        case .hybrid:            return "Meeting Mode (ZH→EN Optimal)"
        case .openAICheap:       return "OpenAI Cheap"
        case .iflytekStandalone: return "iFLYTEK Live"
        case .groq:              return "Groq Whisper + Llama"
        case .qwen:              return "Qwen3 LiveTranslate"
        }
    }

    /// Short subtitle shown next to the name in the preset card.
    var bestFor: String {
        switch self {
        case .openAIRealtime:
            return "Premium quality · lowest latency"
        case .hybrid:
            return "Long Chinese business meetings"
        case .openAICheap:
            return "Budget-friendly · longer sessions"
        case .iflytekStandalone:
            return "China network · iFLYTEK only"
        case .groq:
            return "Fastest cheap pipeline"
        case .qwen:
            return "Alibaba DashScope · ZH-native"
        }
    }

    /// Longer description rendered on the detail row.
    var subtitle: String {
        switch self {
        case .openAIRealtime:
            return "End-to-end OpenAI WebSocket. Native voice output. The default for first-time users."
        case .hybrid:
            return "OpenAI Whisper transcribes Chinese with a Mandarin business-vocabulary bias, then gpt-4o-mini translates into natural English. Rock-solid for hour-long meetings — no rotating sessions, no per-utterance disconnects. ~$0.005/min."
        case .openAICheap:
            return "Whisper transcribes, gpt-4o-mini translates. ~60× cheaper than Realtime at the cost of ~1 s extra latency."
        case .iflytekStandalone:
            return "iFLYTEK IAT + xftrans. Single provider, China-friendly, no OpenAI key needed. IAT's single-utterance protocol means short sentences only — long continuous meetings will hit reconnect loops."
        case .groq:
            return "Sub-second STT + MT via Groq. Strong throughput, weaker English translation than gpt-4o-mini."
        case .qwen:
            return "Alibaba's realtime translation. Strong for Mandarin source, single provider."
        }
    }

    /// Provider-tier cost label — purely for visual scanning, not
    /// a price guarantee.
    var costTier: CostTier {
        switch self {
        case .openAIRealtime:    return .premium
        case .hybrid:            return .standard
        case .openAICheap:       return .budget
        case .iflytekStandalone: return .budget
        case .groq:              return .veryCheap
        case .qwen:              return .standard
        }
    }

    /// SF Symbol for the preset card icon.
    var iconName: String {
        switch self {
        case .openAIRealtime:    return "bolt.circle.fill"
        case .hybrid:            return "link.circle.fill"
        case .openAICheap:       return "creditcard.circle.fill"
        case .iflytekStandalone: return "flag.circle.fill"
        case .groq:              return "speedometer"
        case .qwen:              return "globe.asia.australia.fill"
        }
    }

    /// Visual accent — preset cards use this for the icon + border
    /// tint so they're easy to tell apart at a glance.
    var accentColor: Color {
        switch self {
        case .openAIRealtime:    return .blue
        case .hybrid:            return Color(red: 0.45, green: 0.30, blue: 0.95) // purple-violet
        case .openAICheap:       return .teal
        case .iflytekStandalone: return .red
        case .groq:              return .orange
        case .qwen:              return Color(red: 0.95, green: 0.40, blue: 0.70) // pink-magenta
        }
    }

    /// Whether this preset is one of the "headline" choices shown
    /// in the top cards row. The remaining ones live under "Other
    /// pipelines" so the primary screen stays focused.
    var isHeadline: Bool {
        switch self {
        case .openAIRealtime, .hybrid, .openAICheap, .iflytekStandalone:
            return true
        case .groq, .qwen:
            return false
        }
    }

    // MARK: - Underlying provider mapping

    /// Which `RealtimeProviderID` to activate when this preset is
    /// selected.
    ///
    /// Hybrid Mode pivot (post-iFLYTEK-IAT-instability decision):
    /// the "Meeting Mode" preset now backs onto `.openAITranscribe`
    /// (OpenAI Whisper + gpt-4o-mini) instead of iFLYTEK. iFLYTEK's
    /// IAT endpoint is single-utterance and rotates sessions every
    /// ~15 s with no inter-rotation recognition, which makes it
    /// effectively unusable for continuous meeting translation.
    /// RTASR (the long-form variant) isn't reachable from the
    /// global SG region for most accounts. OpenAI Whisper handles
    /// Chinese well, is rock-solid for hour-long sessions, and
    /// costs 10× less per minute than iFLYTEK ever did. The
    /// `meetingProfile` flag drives a Mandarin-business-tuned
    /// system prompt downstream so the translation quality stays
    /// targeted to the use case.
    var primaryProvider: RealtimeProviderID {
        switch self {
        case .openAIRealtime:    return .openAI
        case .hybrid:            return .openAITranscribe   // pivoted from .iflytek
        case .openAICheap:       return .openAITranscribe
        case .iflytekStandalone: return .iflytek
        case .groq:              return .groq
        case .qwen:              return .qwen
        }
    }

    /// Whether the iFLYTEK-internal "Hybrid MT" flag (xftrans →
    /// gpt-4o-mini) should be on. Only meaningful when the active
    /// provider is `.iflytek`; for OpenAI-backed presets it's a
    /// no-op. We keep the flag for legacy reasons (Settings →
    /// iFLYTEK Hotwords still exposes it).
    var hybridFlag: Bool {
        // Was true for `.hybrid` when Hybrid still meant
        // "iFLYTEK + OpenAI". Since the preset now backs onto
        // OpenAI directly, the flag is unused for this preset.
        false
    }

    /// Whether this preset wants the Meeting-Mode profile — i.e. a
    /// Mandarin-business-tuned system prompt on the OpenAI
    /// transcribe pipeline. Currently only `.hybrid` opts in.
    var meetingProfile: Bool {
        switch self {
        case .hybrid: return true
        default:      return false
        }
    }

    /// Providers whose credentials this preset needs to fully run.
    /// Drives the "credentials required" check on each card.
    var requiredProviders: [RealtimeProviderID] {
        switch self {
        case .openAIRealtime:               return [.openAI]
        case .openAICheap:                  return [.openAITranscribe]
        case .hybrid:                       return [.openAITranscribe]   // pivoted — no iFLYTEK needed
        case .iflytekStandalone:            return [.iflytek]
        case .groq:                         return [.groq]
        case .qwen:                         return [.qwen]
        }
    }

    // MARK: - Inverse mapping

    /// Resolve a preset from the live (providerID, meetingProfile)
    /// tuple. Used by the view model to render which preset is
    /// currently active.
    ///
    /// The boolean parameter name `meetingProfileOn` preserves the
    /// call-site `hybridOn:` argument label as a transitional alias
    /// (see call site in TranslationViewModel) so the rename is a
    /// one-step change.
    static func from(providerID: RealtimeProviderID, hybridOn: Bool) -> PipelinePreset {
        // `hybridOn` here is the OpenAITranscribe service's
        // meeting-profile flag (see TranslationViewModel.currentPipelinePreset
        // for how it's read).
        switch providerID {
        case .openAITranscribe:
            return hybridOn ? .hybrid : .openAICheap
        case .openAI:           return .openAIRealtime
        case .iflytek:          return .iflytekStandalone
        case .groq:             return .groq
        case .qwen:             return .qwen
        case .anthropic, .gemini, .elevenLabs, .miniMax, .deepSeek:
            // Fall back to OpenAI Realtime for non-translator
            // providers (voice engines + MT engines like DeepSeek)
            // — they shouldn't be primary anyway, this is just a
            // safe default.
            return .openAIRealtime
        }
    }

    // MARK: - Helpers

    enum CostTier: String {
        case veryCheap, budget, standard, premium

        var label: String {
            switch self {
            case .veryCheap: return "$"
            case .budget:    return "$"
            case .standard:  return "$$"
            case .premium:   return "$$$$"
            }
        }

        var color: Color {
            switch self {
            case .veryCheap, .budget: return .green
            case .standard:           return .blue
            case .premium:            return .orange
            }
        }
    }
}
