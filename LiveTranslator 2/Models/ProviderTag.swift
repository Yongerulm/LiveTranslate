import SwiftUI

/// A use-case tag attached to a provider — drives the small chip row
/// shown next to each provider's name in the picker UI.
///
/// Tags are picked to match the questions users actually ask themselves
/// when choosing a provider:
///   * "Which one is best for casual conversation?" → `.cheapest`
///   * "Which gives the most natural voice?" → `.bestQuality`
///   * "Which works behind the Great Firewall?" → `.china`
///   * "I'm offline / want to skip the network voice bill" → `.offlineVoice`
///   * "I'm translating mostly Chinese" → `.bestForChinese`
///
/// Order matters in `tags(for:)` below — the first tag is the most
/// prominent one for that provider and gets the colored chip; later
/// ones are secondary.
enum ProviderTag: String, CaseIterable, Identifiable {
    case bestQuality
    case cheapest
    case fastest
    case china
    case voiceCloning
    case offlineVoice
    case bestForChinese

    var id: String { rawValue }

    /// Label shown inside the chip.
    var displayName: String {
        switch self {
        case .bestQuality:    return "Best quality"
        case .cheapest:       return "Cheapest"
        case .fastest:        return "Fastest"
        case .china:          return "China-friendly"
        case .voiceCloning:   return "Voice cloning"
        case .offlineVoice:   return "Offline voice"
        case .bestForChinese: return "Best for Chinese"
        }
    }

    /// SF Symbol shown in front of the chip label.
    var iconName: String {
        switch self {
        case .bestQuality:    return "star.fill"
        case .cheapest:       return "tag.fill"
        case .fastest:        return "bolt.fill"
        case .china:          return "globe.asia.australia.fill"
        case .voiceCloning:   return "waveform.and.person.filled"
        case .offlineVoice:   return "iphone.gen3"
        case .bestForChinese: return "character.bubble"
        }
    }

    /// Chip background / foreground tint. Picked from the system
    /// palette so chips remain legible in both light and dark mode.
    var tintColor: Color {
        switch self {
        case .bestQuality:    return .yellow
        case .cheapest:       return .green
        case .fastest:        return .orange
        case .china:          return .red
        case .voiceCloning:   return .purple
        case .offlineVoice:   return .blue
        case .bestForChinese: return .pink
        }
    }
}

extension RealtimeProviderID {

    /// Use-case tags for this provider — surfaced as chips in the
    /// provider picker UI so users can pattern-match on intent rather
    /// than reading every description in full.
    ///
    /// Curated, not exhaustive: at most ~3 tags per provider so the
    /// chip row stays readable on narrow screens. Order = visual order.
    var tags: [ProviderTag] {
        switch self {
        case .openAI:
            // The premium realtime path. Best voice, best ASR, highest
            // bill — recommend it for important conversations.
            return [.bestQuality, .voiceCloning]

        case .openAITranscribe:
            // The cost-saver path. Same OpenAI key, 60× cheaper.
            return [.cheapest, .offlineVoice]

        case .groq:
            // Sub-second latency pipeline. Cheap AND fast.
            return [.fastest, .cheapest, .offlineVoice]

        case .iflytek:
            // Chinese-language specialist with a generous free tier and
            // a China-mainland endpoint. The historical "best for
            // Chinese" pick before Qwen shipped.
            return [.bestForChinese, .china, .cheapest]

        case .qwen:
            // Native realtime with voice cloning. Specifically tuned
            // for East Asian languages — Chinese included.
            return [.bestForChinese, .voiceCloning, .china]

        case .gemini:
            // Hidden in the UI today; keep the tagging consistent for
            // when it returns.
            return [.bestQuality]

        case .anthropic:
            // Scaffolded text pipeline — no recommendation yet.
            return []

        case .elevenLabs:
            // TTS-only voice engine — premium synth quality and the
            // most flexible voice library on the market. Not a
            // translator, so no language tags.
            return [.bestQuality, .voiceCloning]

        case .miniMax:
            // TTS-only voice engine, China-first. 300+ system voices,
            // strong on Mandarin and other Asian languages, accessible
            // from inside the Great Firewall without VPN.
            return [.china, .bestForChinese, .voiceCloning]

        case .deepSeek:
            // MT-only chat plugin, China-accessible without VPN.
            // Reusing the China + best-for-Chinese tags so users
            // searching for "China" / "Mandarin" surface it.
            return [.china, .bestForChinese]
        }
    }
}
