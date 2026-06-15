import Foundation
import Combine

// MARK: - Provider abstraction

/// Identifies a single realtime translation provider implementation. Each
/// concrete service (`OpenAIRealtimeService`, `GeminiRealtimeService`)
/// reports its providerID so the view model and UI know which one
/// produced an event.
protocol RealtimeTranslationProvider: AnyObject {
    var providerID: RealtimeProviderID { get }
    var delegate: RealtimeTranslationDelegate? { get set }
    var targetLanguageCode: String { get }
    /// Changes whenever a provider creates a new logical realtime session.
    /// The view model uses this to discard stale callbacks after reconnects
    /// and to make transcript ingestion idempotent across lifecycle bounces.
    var sessionIdentity: UUID { get }
    func configure(apiKey: String)
    func updateTargetLanguage(_ code: String)
    /// Inform the provider which language the user is speaking. Most
    /// providers (OpenAI Realtime, Gemini Live) auto-detect and treat
    /// this as a hint at most. iFLYTEK IAT cannot auto-detect and
    /// requires this to be set explicitly per session, so changing this
    /// while connected forces a reconnect to apply the new language.
    /// Default protocol implementation below is a no-op so existing
    /// providers don't need any code changes.
    func updateSourceLanguage(_ code: String)
    func setVoice(_ voice: String)
    func setChinaNetworkModeEnabled(_ isEnabled: Bool)
    func connect()
    func disconnect()
    func sendAudioData(_ data: Data)
    func refreshSession(reason: String)
}

extension RealtimeTranslationProvider {
    /// Default: source language is auto-detected. iFLYTEK overrides this
    /// to thread the value through to its IAT business config.
    func updateSourceLanguage(_ code: String) { /* no-op */ }
}

@MainActor
protocol RealtimeTranslationDelegate: AnyObject {
    func realtimeService(_ service: any RealtimeTranslationProvider, didChangeConnectionState state: APIConnectionState)
    func realtimeService(_ service: any RealtimeTranslationProvider, didUpdateHealth health: RealtimeConnectionHealth)
    func realtimeServiceDidConnect(_ service: any RealtimeTranslationProvider)
    func realtimeServiceDidDisconnect(_ service: any RealtimeTranslationProvider, error: Error?)
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String)
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String)
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String, phase: TranscriptEventPhase)
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String, phase: TranscriptEventPhase)
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String, phase: TranscriptEventPhase, sessionID: UUID)
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String, phase: TranscriptEventPhase, sessionID: UUID)
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputAudio data: Data)
    func realtimeService(_ service: any RealtimeTranslationProvider, didEncounterError error: AppError)
    /// Optional callback: the service has observed the source language
    /// of an utterance (either via server-side metadata or on-device
    /// detection). The view model uses this to update the "Last
    /// detected: X" indicator in the header.
    func realtimeService(_ service: any RealtimeTranslationProvider, didDetectSourceLanguage code: String)

    /// Phase 2 (Meeting Mode) — emitted when the service produces an
    /// ADDITIONAL translation beyond the primary `output` stream.
    /// Currently used for the chained EN→DE translation that
    /// populates the German column in 3-column meeting view.
    ///
    /// `language` is the ISO 2-letter code of the secondary
    /// translation's TARGET language (e.g. "de"). `segmentID` is
    /// the shared correlation UUID (same as the corresponding ZH
    /// source segment and EN translation segment) so the view
    /// model can stitch the columns together.
    ///
    /// Default no-op — only the view model running with Meeting
    /// pipeline active cares about this signal.
    func realtimeService(_ service: any RealtimeTranslationProvider,
                         didReceiveSecondaryTranslation text: String,
                         language: String,
                         phase: TranscriptEventPhase,
                         segmentID: UUID)
}

extension RealtimeTranslationDelegate {
    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String, phase: TranscriptEventPhase) {
        realtimeService(service, didReceiveOutputTranscript: text, phase: phase, sessionID: service.sessionIdentity)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String, phase: TranscriptEventPhase) {
        realtimeService(service, didReceiveInputTranscript: text, phase: phase, sessionID: service.sessionIdentity)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String, phase: TranscriptEventPhase, sessionID: UUID) {
        realtimeService(service, didReceiveOutputTranscript: text)
    }

    /// Default no-op for the Phase-2 secondary translation hook.
    /// Only the meeting-mode view-model path implements it.
    func realtimeService(_ service: any RealtimeTranslationProvider,
                         didReceiveSecondaryTranslation text: String,
                         language: String,
                         phase: TranscriptEventPhase,
                         segmentID: UUID) { /* no-op */ }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String, phase: TranscriptEventPhase, sessionID: UUID) {
        realtimeService(service, didReceiveInputTranscript: text)
    }

    /// Default: no-op. Most callers don't need to react to detected-
    /// language signals; the view model overrides this to update its
    /// `lastDetectedSourceLanguage` published property.
    func realtimeService(_ service: any RealtimeTranslationProvider, didDetectSourceLanguage code: String) {}
}

/// Backwards-compatibility alias so any older reference still compiles.
typealias OpenAIRealtimeServiceDelegate = RealtimeTranslationDelegate

// MARK: - Provider abstraction (foundation for multi-provider support)

/// Identifies a realtime-translation provider. Today only OpenAI is wired
/// up; the enum is here so the rest of the app can switch on provider ID
/// without engaging the actual provider machinery.
/// How a provider delivers translation. Distinct from `isAvailable` —
/// this describes the *technical mechanism*, not the implementation status.
enum ProviderKind: String, Codable {
    /// Single WebSocket carries audio in + audio/text out in realtime
    /// (e.g. OpenAI Realtime, Gemini Live, iFLYTEK Spark Realtime).
    case realtime
    /// Multi-stage pipeline: STT → LLM → TTS. Higher latency, but works
    /// with text-only LLMs like Claude. Each stage may use a different
    /// provider.
    case textPipeline
    /// Text-to-speech-only plugin — not a translator at all. Used to
    /// upgrade the audio output of text-only translation providers
    /// (Groq, iFLYTEK, OpenAI Cheap) from iOS' system voices to a
    /// premium synthesizer like ElevenLabs. Entries with this kind:
    ///   * appear in the AI Providers list (so the key can be saved)
    ///   * never get the "Active" / "Activate" treatment — there's
    ///     nothing to activate, they're a side-channel
    ///   * show a "VOICE ENGINE" pill instead of "ACTIVE"
    case voiceEngine
    /// Machine-translation plugin — not a complete pipeline on its
    /// own. Used as a drop-in MT replacement inside another
    /// pipeline (e.g. DeepSeek replacing OpenAI's gpt-4o-mini in
    /// the iFLYTEK Hybrid path). Entries with this kind:
    ///   * appear in the AI Providers list (so the key can be saved)
    ///   * never become the active primary provider — they augment
    ///     another translator, they don't replace it
    ///   * surface in their own "Translation Plugins" section
    ///     between Translators and Voice Engines
    case mtEngine
}

enum RealtimeProviderID: String, Codable, CaseIterable, Identifiable {
    case openAI
    case openAITranscribe  // Pipeline — gpt-4o-mini-transcribe (STT) + gpt-4o-mini (MT) + iOS TTS · ~60× cheaper than .openAI
    case anthropic    // Text-pipeline (Claude has no native realtime audio)
    case gemini       // Realtime — wired up but hidden from UI (Google Cloud setup too complex for casual users)
    case iflytek      // Pipeline — wired up (China-friendly default)
    case groq         // Pipeline — Groq Whisper + Llama (fast & cheap, sub-second latency)
    case qwen         // Realtime — Qwen3.5-LiveTranslate-Flash over DashScope WebSocket (18 langs, ~3s latency, native voice cloning)
    case elevenLabs   // Voice-engine plugin (not a translator) — premium TTS for text-only providers
    case miniMax      // Voice-engine plugin — China-friendly TTS alternative to ElevenLabs (api.minimax.io /v1/t2a_v2)
    case deepSeek     // MT-engine plugin — China-accessible LLM (api.deepseek.com, OpenAI-compatible) used as an alternative to gpt-4o-mini in the iFLYTEK Hybrid MT path. Lets users drop VPN entirely.

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAI:           return "OpenAI (Realtime)"
        case .openAITranscribe: return "OpenAI Cheap (Transcribe + Mini)"
        case .anthropic:        return "Anthropic Claude"
        case .gemini:            return "Google Gemini Live"
        case .iflytek:          return "iFLYTEK Live"
        case .groq:             return "Groq (Whisper + Llama)"
        case .qwen:             return "Alibaba Qwen"
        case .elevenLabs:       return "ElevenLabs (Voice Engine)"
        case .miniMax:          return "MiniMax (Voice Engine)"
        case .deepSeek:         return "DeepSeek (MT Engine)"
        }
    }

    /// Whether the provider is *functionally wired up today*. Don't confuse
    /// with `kind` — kind describes the architectural approach, this flag
    /// describes whether the code path actually runs.
    var isAvailable: Bool {
        switch self {
        case .openAI:           return true
        case .openAITranscribe: return true   // gpt-4o-mini-transcribe + gpt-4o-mini pipeline is wired up
        case .iflytek:          return true   // iFLYTEK IAT + xftrans pipeline is wired up
        case .groq:             return true   // Groq Whisper + Llama pipeline is wired up
        case .gemini:           return true   // Wired up but `isVisibleInUI == false`
        case .qwen:             return true   // Qwen3.5-LiveTranslate-Flash WebSocket integration is wired up
        case .elevenLabs:       return true   // Key storage available; TTS hookup into SpeechOutputService is the follow-up step
        case .miniMax:          return true   // T2A v2 REST integration is wired up — China-friendly alternative to ElevenLabs
        case .deepSeek:         return true   // OpenAI-compatible chat completions; plugs into Hybrid MT path
        default:                return false
        }
    }

    /// Whether the provider should appear in Settings → Providers and in
    /// the active-provider switcher. Lets us keep code around (so we can
    /// re-enable later) without surfacing a confusing/half-broken option
    /// to end users.
    ///
    /// Gemini stays in the codebase (so its service class compiles, and
    /// stored Keychain entries survive) but is hidden from the UI because
    /// the Google Cloud setup needed to actually use Gemini Live is too
    /// complex for the target audience — API key restrictions, service
    /// account binding, billing project linkage, and Live API enrollment
    /// each cost users a frustrating amount of time. Re-enable by
    /// returning true for `.gemini` here.
    var isVisibleInUI: Bool {
        switch self {
        case .gemini:    return false   // Code retained, hidden — Google Cloud setup too complex for end users
        case .anthropic: return false   // Text-pipeline scaffolding only; no working service yet
        default:         return true
        }
    }

    var kind: ProviderKind {
        switch self {
        case .anthropic:        return .textPipeline
        case .openAITranscribe: return .textPipeline   // gpt-4o-mini-transcribe (STT) → gpt-4o-mini (MT) → iOS TTS
        case .groq:             return .textPipeline   // Whisper STT → Llama MT → iOS TTS
        case .iflytek:          return .textPipeline   // IAT STT → xftrans MT → iOS TTS
        case .elevenLabs:       return .voiceEngine    // TTS-only plugin, not a translator
        case .miniMax:          return .voiceEngine    // TTS-only plugin, not a translator
        case .deepSeek:         return .mtEngine       // MT-only plugin — drop-in for gpt-4o-mini inside the iFLYTEK Hybrid pipeline
        default:                return .realtime
        }
    }

    /// `true` iff this provider's WebSocket actually streams audio
    /// bytes back to the client (independent of whether they're text
    /// transcripts or PCM). Drives the "OpenAI Voice" picker option
    /// in Settings — that mode only makes sense when there's a
    /// native audio stream to pipe through it. Text-only pipeline
    /// providers (Groq, iFLYTEK, OpenAI Cheap) produce text only;
    /// picking the native-audio mode while one of them is active
    /// would silently produce no sound, so the picker greys it out.
    var hasNativeAudio: Bool {
        switch self {
        case .openAI:   return true   // gpt-realtime streams 24 kHz PCM via session.output_audio.delta
        case .qwen:     return true   // Qwen3.5-LiveTranslate streams 24 kHz PCM via response.audio.delta
        case .gemini:   return true   // Gemini Live streams audio (hidden in UI today, but property reflects reality)
        default:        return false
        }
    }

    /// Which transcript phase carries the *speakable* output for this
    /// provider. The view model's TTS pipeline routes one phase per
    /// segment to `SpeechOutputService.enqueue`; routing both would
    /// double-speak every sentence.
    ///
    /// Background:
    ///   * Streaming providers (OpenAI Realtime, Qwen, Gemini, Groq's
    ///     SSE Llama path, OpenAI Transcribe's `chat.completions`
    ///     stream) deliver translation tokens incrementally as
    ///     `phase: .delta`. The buffer in `SpeechOutputService` is
    ///     designed for exactly this — chunks accumulate until a
    ///     sentence-final punctuation arrives or the idle timer
    ///     elapses. The trailing `.final` (when present) is just a
    ///     "this segment is locked" signal; speaking it again would
    ///     replay the sentence the user already heard.
    ///   * Non-streaming pipelines deliver the WHOLE translated
    ///     sentence in one shot as `phase: .final`. There are no
    ///     deltas — iFLYTEK's xftrans is a single HTTP POST per
    ///     recognized chunk; Anthropic's scaffolded path is the same
    ///     shape. Routing `.delta` (the today-default) silently drops
    ///     these because no `.delta` is ever emitted.
    ///
    /// This was the iFLYTEK + ElevenLabs / iFLYTEK + iOS Voice silent-
    /// audio bug: the audio mode resolved correctly (`.elevenLabs`),
    /// the translation reached the screen, but the view model never
    /// called `enqueue` because it was filtering on `phase == .delta`
    /// — and iFLYTEK only ever emits `.final`. Now the speakable
    /// phase is named explicitly per provider.
    var speakableTranscriptPhase: TranscriptEventPhase {
        switch self {
        case .iflytek:   return .final   // xftrans is per-segment final-only
        case .anthropic: return .final   // Scaffolded path mirrors iFLYTEK (final-only when wired)
        default:         return .delta   // Everyone else streams deltas
        }
    }

    var requiresChinaNetwork: Bool {
        switch self {
        case .iflytek, .qwen, .deepSeek: return true   // DeepSeek's api.deepseek.com is reachable from China without VPN — same regional bucket as the other China-friendly providers.
        default:              return false
        }
    }

    /// Endpoint URL skeleton — useful for diagnostics and as a single
    /// source of truth.
    var documentedEndpoint: String {
        switch self {
        case .openAI:           return "wss://api.openai.com/v1/realtime/translations"
        case .openAITranscribe: return "https://api.openai.com/v1/audio/transcriptions (gpt-4o-mini-transcribe) + /chat/completions (gpt-4o-mini)"
        case .anthropic:        return "https://api.anthropic.com/v1/messages (text streaming) + STT/TTS via OpenAI"
        case .gemini:           return "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        case .iflytek:          return "wss://ist-api.xfyun.cn/v2/ist (HMAC-SHA256 signed URL)"
        case .groq:             return "https://api.groq.com/openai/v1/audio/transcriptions + /chat/completions"
        case .qwen:             return "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen3-livetranslate-flash-realtime (Alibaba Cloud DashScope)"
        case .elevenLabs:       return "https://api.elevenlabs.io/v1/text-to-speech/{voice_id} (xi-api-key auth)"
        case .miniMax:          return "https://api.minimax.io/v1/t2a_v2?GroupId={groupID} (Bearer auth + GroupID query param)"
        case .deepSeek:         return "https://api.deepseek.com/chat/completions (Bearer auth, OpenAI-compatible)"
        }
    }

    /// Providers for which we ship a hand-written setup guide
    /// (`ProviderSetupGuide`). Used by both the first-launch onboarding
    /// and the Settings → AI Providers expanded panel. Keep in sync
    /// with `GuideContent.for(provider:)` in `ProviderSetupGuide.swift`.
    static var providersWithSetupGuide: Set<RealtimeProviderID> {
        [.openAI, .openAITranscribe, .groq, .iflytek, .qwen, .elevenLabs, .miniMax]
    }

    /// Whether this provider needs more than one credential field.
    /// iFLYTEK needs three (AppID + APIKey + APISecret); MiniMax needs
    /// two (API Key + GroupID). Drives the Settings UI to show extra
    /// input fields and triggers the bundle-style storage paths in
    /// KeychainHelper.
    var requiresMultiCredential: Bool {
        switch self {
        case .iflytek: return true
        case .miniMax: return true
        default:       return false
        }
    }

    /// Voices available for output speech. Only OpenAI's list is wired up
    /// to actually be transmitted to the realtime service today; the rest
    /// are pre-populated so the user can choose their preferred voice
    /// now and have it active automatically when integrations land.
    var availableVoices: [ProviderVoice] {
        switch self {
        case .openAI:
            return [
                ProviderVoice(id: "alloy",   displayName: "Alloy",   description: "Balanced, neutral"),
                ProviderVoice(id: "ash",     displayName: "Ash",     description: "Confident, warm"),
                ProviderVoice(id: "ballad",  displayName: "Ballad",  description: "Calm, melodic"),
                ProviderVoice(id: "coral",   displayName: "Coral",   description: "Bright, friendly"),
                ProviderVoice(id: "echo",    displayName: "Echo",    description: "Crisp, articulate"),
                ProviderVoice(id: "sage",    displayName: "Sage",    description: "Thoughtful, measured"),
                ProviderVoice(id: "shimmer", displayName: "Shimmer", description: "Soft, expressive"),
                ProviderVoice(id: "verse",   displayName: "Verse",   description: "Rhythmic, lively")
            ]
        case .openAITranscribe:
            // Text-only pipeline — has no native voice of its own.
            // Spoken output is controlled GLOBALLY via Settings →
            // Headphones → "Speak Translation" (iOS Voice / OpenAI /
            // ElevenLabs). Returning an empty array here causes
            // `ProviderDetailView` to hide the per-provider Voice
            // section entirely, since picking between iOS quality
            // tiers in the provider page was just clutter — iOS
            // picks the right voice for the language on its own.
            return []
        case .anthropic:
            // Claude itself doesn't synthesize speech. The pipeline plan is:
            // audio → Whisper (OpenAI) → Claude (translate) → OpenAI TTS.
            // So we expose OpenAI's TTS voices here too — the user picks
            // the voice for the TTS stage of a future Claude pipeline.
            return [
                ProviderVoice(id: "alloy",   displayName: "Alloy",   description: "TTS via OpenAI · balanced"),
                ProviderVoice(id: "coral",   displayName: "Coral",   description: "TTS via OpenAI · friendly"),
                ProviderVoice(id: "sage",    displayName: "Sage",    description: "TTS via OpenAI · measured"),
                ProviderVoice(id: "shimmer", displayName: "Shimmer", description: "TTS via OpenAI · soft"),
                ProviderVoice(id: "verse",   displayName: "Verse",   description: "TTS via OpenAI · lively")
            ]
        case .gemini:
            return [
                ProviderVoice(id: "Aoede",  displayName: "Aoede",  description: "Default · clear"),
                ProviderVoice(id: "Charon", displayName: "Charon", description: "Deep, steady"),
                ProviderVoice(id: "Fenrir", displayName: "Fenrir", description: "Strong, assertive"),
                ProviderVoice(id: "Kore",   displayName: "Kore",   description: "Warm, neutral"),
                ProviderVoice(id: "Puck",   displayName: "Puck",   description: "Bright, playful")
            ]
        case .iflytek:
            // Text-only pipeline — see `.openAITranscribe` above for
            // the rationale. Spoken output is controlled globally in
            // Settings → Headphones, not here.
            return []
        case .groq:
            // Text-only pipeline — see `.openAITranscribe` above.
            return []
        case .elevenLabs:
            // Curated subset of ElevenLabs' shared voice library. The
            // IDs are stable public voice IDs from ElevenLabs' default
            // catalogue — they're available on every ElevenLabs
            // account without needing to clone. Users can extend this
            // later by entering custom voice IDs (UI TBD).
            return [
                ProviderVoice(id: "21m00Tcm4TlvDq8ikWAM", displayName: "Rachel",  description: "Warm female · calm, conversational"),
                ProviderVoice(id: "AZnzlk1XvdvUeBnXmlld", displayName: "Domi",    description: "Strong female · confident"),
                ProviderVoice(id: "EXAVITQu4vr4xnSDxMaL", displayName: "Bella",   description: "Soft female · friendly"),
                ProviderVoice(id: "ErXwobaYiN019PkySvjV", displayName: "Antoni",  description: "Well-rounded male · neutral"),
                ProviderVoice(id: "MF3mGyEYCl7XYWbV9V6O", displayName: "Elli",    description: "Young female · emotional"),
                ProviderVoice(id: "TxGEqnHWrfWFTfGW9XjX", displayName: "Josh",    description: "Deep male · narrative"),
                ProviderVoice(id: "VR6AewLTigWG4xSOukaG", displayName: "Arnold",  description: "Crisp male · authoritative"),
                ProviderVoice(id: "pNInz6obpgDQGcFmaJgB", displayName: "Adam",    description: "Deep male · confident"),
                ProviderVoice(id: "yoZ06aMxZJJ28mfd3POQ", displayName: "Sam",     description: "Casual male · raspy")
            ]

        case .qwen:
            // Voices documented for qwen3-livetranslate-flash-realtime.
            // Cherry / Nofish work across all 10 audio-output languages
            // (zh, en, fr, de, ru, it, es, pt, ja, ko). The accent voices
            // are Chinese-only — they still SEND fine for non-Chinese
            // targets but the server falls back to a default voice. We
            // expose them so users translating into Chinese can pick a
            // regional accent (Shanghai, Beijing, Sichuan, Cantonese,
            // Tianjin); the description makes the constraint explicit.
            return [
                ProviderVoice(id: "Cherry", displayName: "Cherry", description: "Default · friendly female, all 10 audio languages"),
                ProviderVoice(id: "Nofish", displayName: "Nofish", description: "Casual male, all 10 audio languages"),
                ProviderVoice(id: "Jada",   displayName: "Jada",   description: "Female · Shanghai accent (Chinese only)"),
                ProviderVoice(id: "Dylan",  displayName: "Dylan",  description: "Male · Beijing accent (Chinese only)"),
                ProviderVoice(id: "Sunny",  displayName: "Sunny",  description: "Female · Sichuan accent (Chinese only)"),
                ProviderVoice(id: "Peter",  displayName: "Peter",  description: "Male · Tianjin accent (Chinese only)"),
                ProviderVoice(id: "Eric",   displayName: "Eric",   description: "Male · Chengdu/Sichuan accent (Chinese only)"),
                ProviderVoice(id: "Kiki",   displayName: "Kiki",   description: "Female · Cantonese only")
            ]
        case .miniMax:
            // Curated subset of MiniMax's 300+ system voices, picked
            // from the OFFICIAL catalog at
            // https://platform.minimax.io/docs/faq/system-voice-id
            //
            // IMPORTANT: the IDs use MiniMax's exact spelling — note
            // `English_CalmWoman` (no underscore inside "CalmWoman"),
            // `English_Trustworth_Man` (with the API's "Trustworth"
            // typo, not "Trustworthy"), and the `Chinese (Mandarin)_…`
            // family (with literal parentheses and space). Any
            // deviation produces a 2054 "voice id not exist" error.
            //
            // Voices speak all 40+ supported translation languages
            // internally — the language label here just describes the
            // voice's original recording style, not a hard
            // restriction on what it can pronounce.
            return [
                ProviderVoice(id: "English_Trustworth_Man",        displayName: "Trustworthy Man",  description: "Male · grounded, multilingual default"),
                ProviderVoice(id: "English_CalmWoman",             displayName: "Calm Woman",       description: "Female · measured, conversational"),
                ProviderVoice(id: "English_ConfidentWoman",        displayName: "Confident Woman", description: "Female · assured, professional"),
                ProviderVoice(id: "English_FriendlyPerson",        displayName: "Friendly Guy",     description: "Male · warm, approachable"),
                ProviderVoice(id: "English_Gentle-voiced_man",     displayName: "Gentle-voiced Man", description: "Male · soft, narrative"),
                ProviderVoice(id: "English_Steadymentor",          displayName: "Reliable Mentor",  description: "Male · steady, instructive"),
                ProviderVoice(id: "English_SereneWoman",           displayName: "Serene Woman",     description: "Female · calm, contemplative"),
                ProviderVoice(id: "English_PatientMan",            displayName: "Patient Man",      description: "Male · measured, deliberate"),
                ProviderVoice(id: "Chinese (Mandarin)_News_Anchor", displayName: "Chinese News Anchor", description: "Female · Mandarin, professional"),
                ProviderVoice(id: "Chinese (Mandarin)_Warm_Bestie", displayName: "Chinese Warm Bestie", description: "Female · Mandarin, friendly"),
                ProviderVoice(id: "German_FriendlyMan",            displayName: "German Friendly Man", description: "Male · German native"),
                ProviderVoice(id: "German_SweetLady",              displayName: "German Sweet Lady", description: "Female · German native")
            ]
        case .deepSeek:
            // MT engine — text-only, no voice catalog. Same
            // pattern as iflytek / groq above.
            return []
        }
    }

    /// Voice picked when the user hasn't made an explicit choice yet.
    var defaultVoiceID: String {
        availableVoices.first?.id ?? "alloy"
    }
}

struct ProviderVoice: Identifiable, Hashable {
    let id: String
    let displayName: String
    let description: String
}

/// Groq-specific quality vs cost mode. Drives Whisper model choice
/// (transcription) and Llama model choice (translation). Stored in
/// UserDefaults via the view model.
enum GroqQualityMode: String, Codable, CaseIterable, Identifiable {
    case fast       // whisper-large-v3-turbo + llama-3.1-8b-instant
    case quality    // whisper-large-v3        + llama-3.3-70b-versatile

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fast:    return "Fast & Cheap"
        case .quality: return "Higher Quality"
        }
    }

    var summary: String {
        switch self {
        case .fast:    return "~300 ms · ~$0.02 / 30 min"
        case .quality: return "~700 ms · ~$0.07 / 30 min"
        }
    }

    var whisperModel: String {
        switch self {
        case .fast:    return "whisper-large-v3-turbo"
        case .quality: return "whisper-large-v3"
        }
    }

    var llamaModel: String {
        switch self {
        case .fast:    return "llama-3.1-8b-instant"
        case .quality: return "llama-3.3-70b-versatile"
        }
    }
}

/// Realtime WebSocket client for the OpenAI translation endpoint.
///
/// All mutable state is owned by `serialQueue`. Delegate callbacks are
/// dispatched to the main queue from inside this class — the delegate (the
/// `@MainActor` view model) can therefore mutate `@Published` properties
/// directly without needing to remember to hop itself.
///
/// The connection lifecycle is modeled as an explicit `Phase` enum (instead of
/// the previous tangle of `isConnecting`/`isSessionConfigured`/`shouldReconnect`
/// booleans), which makes "stuck Connecting…" states unreachable.
final class OpenAIRealtimeService: NSObject, RealtimeTranslationProvider {

    let providerID: RealtimeProviderID = .openAI

    // MARK: - Public surface

    weak var delegate: RealtimeTranslationDelegate?
    private(set) var targetLanguageCode: String
    /// Realtime endpoint source-language pin. "auto" lets the server
    /// detect, anything else (e.g. "zh", "de") forces the recognizer
    /// onto that specific language and stops the recurring
    /// language-flapping we saw in field tests where the model
    /// switched back and forth between source candidates on short
    /// utterances.
    private(set) var sourceLanguageCode: String = "auto"
    private(set) var sessionIdentity = UUID()

    init(targetLanguageCode: String) {
        self.targetLanguageCode = targetLanguageCode
        super.init()
    }

    func configure(apiKey: String) {
        serialQueue.async { [weak self] in
            self?.apiKey = apiKey
        }
    }

    /// Update the desired output language. If we're currently connected,
    /// trigger a clean session refresh (reconnect) so the new system
    /// message is the only active instruction — adding a *second* system
    /// message on top of the old one would otherwise leave the model
    /// confused about which target language to honor.
    func updateTargetLanguage(_ languageCode: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.targetLanguageCode != languageCode
            self.targetLanguageCode = languageCode
            if didChange, case .connected = self.phase {
                self.audioQueue.removeAll(keepingCapacity: true)
                self.record("Target language changed → session refresh")
                self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
            }
        }
    }

    /// Pin the source language for OpenAI Realtime's recognizer.
    ///
    /// Without this, the Realtime endpoint runs full auto-detection
    /// on every utterance, which on short fragments / pauses / filler
    /// words can flap between candidate languages — the user sees
    /// the translation switch source mid-conversation even though
    /// they're speaking the same language throughout.
    ///
    /// The fix: when the user explicitly picks a source language in
    /// Settings (non-"auto"), tell the server to lock recognition to
    /// that language via `audio.input.transcription.language` in
    /// session.update (current schema; the older flat
    /// `input_audio_transcription` field was deprecated by OpenAI in
    /// mid-2026 and produced "Unknown parameter" handshake failures
    /// when sent — see Phase 6E fix).
    ///
    /// If the user keeps `auto`, we don't send the field — the
    /// server stays in auto-detect mode (same as before this
    /// override existed).
    ///
    /// Forces a session refresh when connected so the new pin takes
    /// effect immediately rather than on the next reconnect.
    func updateSourceLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.sourceLanguageCode != code
            self.sourceLanguageCode = code
            if didChange, case .connected = self.phase {
                self.audioQueue.removeAll(keepingCapacity: true)
                self.record("Source language changed → session refresh (now \(code))")
                self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
            }
        }
    }

    func setChinaNetworkModeEnabled(_ isEnabled: Bool) {
        serialQueue.async { [weak self] in
            self?.chinaNetworkModeEnabled = isEnabled
        }
    }

    /// Tell the realtime translation endpoint whether we want it to
    /// stream synthesized audio output. When `false`, we send a
    /// follow-up `session.update` with `output_modalities: ["text"]`
    /// after the language hint. The cost saving for users who selected
    /// the iOS-Voice or Off speech-output mode is substantial: OpenAI
    /// bills ~$0.24/min for output audio on the translations endpoint,
    /// and we were paying that even though the audio bytes were
    /// landing on the floor.
    ///
    /// SAFETY: the `output_modalities` field is not explicitly
    /// documented for `/v1/realtime/translations`. If the server
    /// rejects it ("Unknown parameter"), the prior language-hint
    /// session.update has ALREADY taken effect so the translation
    /// still works — the server just keeps streaming audio we ignore.
    /// `handleServerErrorOnQueue` classifies unknown-field errors as
    /// recoverable, so the socket stays up. This is the safest
    /// possible probe.
    func setWantServerAudioOutput(_ wantAudio: Bool) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.wantServerAudioOutput != wantAudio
            self.wantServerAudioOutput = wantAudio
            // If already connected, push the new modality hint
            // immediately so the change applies to the next
            // utterance. No reconnect needed — it's a runtime hint.
            if didChange, case .connected = self.phase {
                self.record("Want-server-audio changed → \(wantAudio)")
                self.sendOutputModalityHintOnQueue()
            }
        }
    }

    /// Set the voice used by the realtime TTS. Applied on the next
    /// session.update. If already connected, we force a refresh so the
    /// new voice takes effect immediately.
    func setVoice(_ voice: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.outputVoice != voice
            self.outputVoice = voice
            if didChange, case .connected = self.phase {
                self.record("Voice changed to \(voice) → session refresh")
                self.audioQueue.removeAll(keepingCapacity: true)
                self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
            }
        }
    }

    func connect() {
        serialQueue.async { [weak self] in
            self?.beginConnectOnQueue(isReconnect: false)
        }
    }

    func disconnect() {
        serialQueue.async { [weak self] in
            self?.teardownOnQueue(intent: .userInitiated, error: nil)
        }
    }

    func sendAudioData(_ data: Data) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.enqueueAudioDataOnQueue(data)
            self.drainAudioQueueOnQueue()
        }
    }

    // MARK: - Internal state

    /// Explicit connection lifecycle.
    private enum Phase: Equatable {
        case idle
        case connecting(generation: Int)
        case connected
        case disconnected(reason: DisconnectReason)
    }

    private enum DisconnectReason: Equatable {
        case userInitiated
        case timedOut
        case heartbeatLost
        case socketClosed
        case sendFailure
        case invalidAPIKey
        case offline
    }

    /// Indicates *why* we're tearing down, which controls whether we
    /// auto-reconnect afterwards.
    private enum TeardownIntent {
        case userInitiated
        case recoverable(DisconnectReason)
    }

    private var phase: Phase = .idle
    private var apiKey: String?
    private var hasHandledSessionReady = false

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?

    private var reconnectAttempts = 0
    private var heartbeatGeneration = 0
    private var heartbeatWorkItem: DispatchWorkItem?
    private var pendingReconnectWorkItem: DispatchWorkItem?
    private var pendingTimeoutWorkItem: DispatchWorkItem?
    private var lastMessageAt = Date.distantPast
    private var lastHeartbeatSentAt: Date?
    private var latestLatencyMs: Int?
    /// Fires every `Constants.API.periodicSessionRefreshSeconds` while
    /// connected, forcing a clean session restart to prune server-side
    /// conversation state. Prevents the long-session context-drift bug.
    private var periodicRefreshWorkItem: DispatchWorkItem?
    private var sessionStartedAt: Date?
    /// Throttle health publishes — without this every audio chunk emits a
    /// health update, which invalidates the SwiftUI view tree at ~60 Hz and
    /// causes the on-screen flicker. 2 Hz is the sweet spot between "stats
    /// feel live" and "no flicker". Real state transitions (connect /
    /// disconnect / reconnect) bypass this via `force: true`.
    private var lastPublishedHealthAt = Date.distantPast
    private var lastPublishedHealth: RealtimeConnectionHealth?
    private let healthPublishMinIntervalSeconds: TimeInterval = 0.5
    private var consecutiveHeartbeatFailures = 0
    private var nextAudioSequence = 0
    private var audioQueue: [BufferedAudioChunk] = []
    private var droppedAudioChunks = 0
    private var sentAudioChunks = 0
    private var receivedOutputAudioChunks = 0
    private var receivedTranscriptDeltas = 0
    private var lastAudioSentAt = Date.distantPast
    /// Phase 9D — last time the WebSocket gave us a transcript
    /// delta on the pure-Realtime path. Used to detect "we're
    /// still pushing audio but the server hasn't said anything
    /// in N seconds" → a server stall, not a client stall.
    private var lastTranscriptDeltaAt = Date.distantPast
    /// Phase 9D — tracks whether we've already logged the current
    /// silent gap so the diagnostic doesn't spam every frame.
    private var wsGapLogged = false
    private var isDrainingAudioQueue = false
    private var chinaNetworkModeEnabled = true
    /// Realtime TTS voice. Sent in session.update.
    private var outputVoice: String = "alloy"
    /// Whether the client wants the server to stream synthesized audio
    /// alongside the transcript. When `false` we attempt to tell the
    /// server "text only" via a follow-up session.update — this is the
    /// big cost-saving knob (~$0.24/min of output-audio billing on
    /// gpt-realtime-translate, vs. $0.06/min input only). The probe is
    /// safe: if the server doesn't recognize the modality field, the
    /// language-hint update from before it has already taken effect,
    /// so we only lose the optimization, not the session. Defaults
    /// `true` to preserve the legacy behavior for callers that never
    /// flip this knob.
    private var wantServerAudioOutput: Bool = true
    /// Tracks whether we've already sent a modality-hint update for the
    /// current session. Lets us suppress redundant sends on reconnect.
    private var lastSentModalityHintWantedAudio: Bool? = nil
    /// Ring buffer of recently emitted transcript deltas to suppress the
    /// occasional duplicate delivery the server makes (e.g. the same text
    /// arriving in both `session.output_transcript.delta` and
    /// `response.audio_transcript.delta`). A duplicate is defined as an
    /// exact-match delta arriving within the dedup window.
    private var recentOutputDeltas: [(text: String, at: Date)] = []
    private var recentInputDeltas: [(text: String, at: Date)] = []
    /// Hash-only dedup for output audio chunks. Comparing raw audio bytes
    /// is fast via hash (Data is Hashable). Same window as text dedup.
    private var recentOutputAudioHashes: [(hash: Int, at: Date)] = []
    private let dedupWindowSeconds: TimeInterval = 1.5
    private let dedupBufferSize = 8
    /// Rolling buffer of the recent input transcript text, used as input
    /// to NLLanguageRecognizer-based source-language detection. OpenAI's
    /// realtime translation endpoint does NOT tell us the source
    /// language directly — the canonical events stream only the source
    /// transcript text. We accumulate enough characters for the on-
    /// device detector to be confident, run detection, then reset the
    /// buffer. Without this the `lastDetectedSourceLanguage` indicator
    /// would never update once set, so a user switching from English
    /// to German mid-conversation would see the header frozen on
    /// English.
    private var inputDetectionBuffer: String = ""
    /// Minimum characters before we ask the language detector. Below
    /// this, NLLanguageRecognizer's verdict is unreliable for closely
    /// related languages (en/de/nl/da etc.).
    private let inputDetectionMinChars: Int = 18
    /// Cap on buffer size so very long utterances without sentence
    /// breaks don't keep growing the buffer indefinitely. After this
    /// we run detection and reset regardless of whether we were going
    /// to emit anyway.
    private let inputDetectionMaxChars: Int = 200

    private let serialQueue = DispatchQueue(label: "com.speechkey.ws")
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.speechkey.ws.delegate"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    // MARK: - Connect lifecycle

    private func beginConnectOnQueue(isReconnect: Bool) {
        guard let apiKey = self.apiKey else {
            emit(state: .invalidAPIKey)
            emit(error: .apiKeyMissing)
            return
        }

        // If we're already actively connecting, just ignore — but if we're
        // *stuck* connecting (rare race), tear it down first.
        if case .connecting = phase {
            record("Connect requested while already connecting")
            return
        }
        if case .connected = phase {
            record("Connect requested while already connected")
            emit(state: .connected)
            return
        }

        if !isReconnect {
            reconnectAttempts = 0
        }

        // Cancel any pending reconnects or timeouts from a previous attempt.
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil

        // Fully tear down any leftover socket — never reuse an old URLSession.
        webSocketTask?.cancel(with: .abnormalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil

        // Drop any in-flight audio chunks. Holding on to them across a
        // reconnect was a confirmed source of context-drift — the server
        // would receive disjointed audio from before the disconnect as if
        // it belonged to the freshly-opened session.
        let droppedOnReconnect = audioQueue.count
        if droppedOnReconnect > 0 {
            audioQueue.removeAll(keepingCapacity: true)
            droppedAudioChunks += droppedOnReconnect
            record("Dropped \(droppedOnReconnect) queued audio chunks on reconnect")
        }

        heartbeatGeneration &+= 1
        let generation = heartbeatGeneration
        sessionIdentity = UUID()
        hasHandledSessionReady = false
        phase = .connecting(generation: generation)

        lastMessageAt = Date()
        lastHeartbeatSentAt = nil
        consecutiveHeartbeatFailures = 0
        // Fresh session — discard whatever was in the input detection
        // buffer; otherwise an old utterance from a previous session
        // could spuriously trigger a language switch as soon as the
        // first delta of the new session arrives.
        inputDetectionBuffer.removeAll(keepingCapacity: true)

        record("Opening realtime websocket (attempt \(reconnectAttempts), generation \(generation))")

        if reconnectAttempts == 0 {
            emit(state: .connecting)
        } else {
            emit(state: .reconnecting(attempt: reconnectAttempts))
        }
        publishHealth(quality: reconnectAttempts == 0 ? .degraded : .reconnecting, event: "Connecting", force: true)

        let urlString = "\(Constants.API.baseURL)?model=\(Constants.API.model)"
        guard let url = URL(string: urlString) else {
            phase = .disconnected(reason: .socketClosed)
            emit(state: .serverUnreachable)
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = Constants.API.connectionTimeoutSeconds
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(Constants.API.safetyIdentifier, forHTTPHeaderField: "OpenAI-Safety-Identifier")

        // Phase 6C extended — same fix as the iFLYTEK IST path:
        // `URLSessionConfiguration.timeoutIntervalForRequest` is
        // the per-packet receive timeout for a WebSocket, not the
        // initial-connect timeout. The default 60 s killed
        // long-lived OpenAI Realtime sockets whenever the user was
        // silent long enough that the server held back its next
        // event. Use a 5-minute ceiling here; our own ping logic
        // (see `pingLoopIfNeeded`) plus the server's keepalive
        // detect a genuinely dead socket much sooner.
        let wsConfig = URLSessionConfiguration.default
        wsConfig.timeoutIntervalForRequest = 60 * 5
        wsConfig.timeoutIntervalForResource = 60 * 60 * 5
        let session = URLSession(configuration: wsConfig, delegate: self, delegateQueue: delegateQueue)
        urlSession = session
        webSocketTask = session.webSocketTask(with: request)
        webSocketTask?.resume()

        // Per-attempt timeout. If the handshake doesn't complete within the
        // window we tear it down and try again (rather than getting stuck
        // forever showing "Connecting…").
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.serialQueue.async {
                guard case .connecting(let currentGeneration) = self.phase,
                      currentGeneration == generation else { return }
                self.record("Connection attempt \(generation) timed out")
                self.teardownOnQueue(intent: .recoverable(.timedOut), error: AppError.webSocketDisconnected)
            }
        }
        pendingTimeoutWorkItem = timeoutItem
        serialQueue.asyncAfter(deadline: .now() + Constants.API.connectionTimeoutSeconds, execute: timeoutItem)
    }

    private func teardownOnQueue(intent: TeardownIntent, error: Error?) {
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil
        heartbeatWorkItem?.cancel()
        heartbeatWorkItem = nil
        periodicRefreshWorkItem?.cancel()
        periodicRefreshWorkItem = nil
        sessionStartedAt = nil
        hasHandledSessionReady = false

        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        heartbeatGeneration &+= 1

        switch intent {
        case .userInitiated:
            phase = .disconnected(reason: .userInitiated)
            emit(disconnect: nil)
            emit(state: .idle)
            publishHealth(quality: .offline, event: "Disconnected", force: true)
        case .recoverable(let reason):
            phase = .disconnected(reason: reason)
            emit(disconnect: error)
            scheduleReconnectOnQueue(reason: reason, error: error)
        }
    }

    private func scheduleReconnectOnQueue(reason: DisconnectReason, error: Error?) {
        if reason == .invalidAPIKey {
            emit(state: .invalidAPIKey)
            emit(error: .apiKeyMissing)
            return
        }

        reconnectAttempts += 1

        let attemptForUser = min(reconnectAttempts, Constants.API.reconnectVisibleAttemptCount)
        emit(state: .reconnecting(attempt: attemptForUser))
        publishHealth(quality: .reconnecting, event: "Recovering connection (\(reason))", force: true)

        let exponential = pow(2.0, Double(reconnectAttempts - 1)) * Constants.API.reconnectMinDelaySeconds
        let cap = Constants.API.reconnectMaxDelaySeconds
        let jitterRange = chinaNetworkModeEnabled
            ? Constants.API.reconnectJitterSecondsChina
            : Constants.API.reconnectJitterSecondsStandard
        let delay = min(cap, exponential) + Double.random(in: 0...jitterRange)

        record("Reconnect attempt \(reconnectAttempts) in \(String(format: "%.1f", delay)) s (reason: \(reason))")

        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.serialQueue.async {
                self.beginConnectOnQueue(isReconnect: true)
            }
        }
        pendingReconnectWorkItem = item
        serialQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Outbound events

    private func sendSessionUpdateOnQueue() {
        // Translations-endpoint session config. We learned the hard way
        // that adding ANY unsupported field (e.g. `voice`) causes the
        // server to silently reject the entire session.update, leaving
        // the session in default "transcribe only" mode — which is what
        // produced the "outputs Spanish instead of English" bug.
        //
        // ⚠️ Regression history: a previous version of this method added
        // `max_response_output_tokens` and `temperature: 0` as an
        // anti-loop measure. Neither field is documented for
        // session-level config on the translations endpoint, so the
        // server silently rejected the whole session.update → fell back
        // to default session (no `audio.output.language` hint) →
        // translations came out in Spanish. Do NOT re-add either field
        // here. Keep this dict tight to documented inputs.
        //
        // So we keep this minimal: only the documented `audio.output.language`
        // hint, plus the strict system instruction injected separately via
        // `conversation.item.create` after session.updated.
        //
        // Confirmed by server warning: the translations endpoint does
        // NOT accept `audio.output.voice` (or `voice` at top level —
        // that produced the Spanish-bug rollback earlier). The server
        // emits: `Unknown parameter: 'session.audio.output.voice'`
        // when it's present, which tears the connection down on the
        // next handshake. The voice the user hears is whatever
        // OpenAI's server-side default picks for the translation —
        // we currently cannot influence it on this endpoint.
        //
        // The `outputVoice` field on the service stays so that
        // Settings UI doesn't lose the user's stored preference,
        // and so that providers WITH voice support (Gemini Live etc.)
        // can still honour it when wired up.
        //
        // Loop-prevention now lives outside session.update:
        //   1. System prompt (Constants.Prompts.translationSystem) carries
        //      explicit CRITICAL rules 9 & 10 forbidding repetition.
        //   2. Client-side N-gram collapse on the streaming delta path
        //      drops re-emitted sentences before they hit the UI.
        // Source-language pin (Phase 4). When the user has explicitly
        // picked a source language (not "auto"), tell the recognizer
        // to lock onto it. This stops the recurring "language flaps
        // back and forth on short utterances" complaint — the
        // hysteresis layer in the view model only protected the UI
        // label, not the actual translation output.
        //
        // For "auto" we omit the field entirely (server stays in
        // auto-detect mode, same behaviour as before this fix).
        // Phase 6D fix — OpenAI Realtime API now nests audio config
        // under `session.audio.{input,output}` instead of the older
        // flat `session.input_audio_transcription` parameter. The old
        // shape produced server warnings:
        //
        //   "Server warning: Unknown parameter:
        //    'session.input_audio_transcription'."
        //
        // which tore down the WebSocket on every handshake, looping
        // through Reconnecting 1, 2, 3, 4… forever (see the bug
        // diagnostic of 2026-06-08 14:25). Moving the language pin
        // under `audio.input.transcription.language` mirrors the
        // server-accepted `audio.output.language` we already use.
        //
        // Phase 6E — re-attempt output voice control under the new
        // schema. The OLD translations endpoint rejected
        // `session.audio.output.voice` outright (see comment block
        // below). The new gpt-realtime-translate iteration (mid-2026
        // schema) appears to accept it. We send the user's picked
        // voice only when it's non-empty AND non-default, so a
        // brand-new install doesn't risk a handshake regression for
        // users who never touched the voice picker. If the server
        // still doesn't like it the warning will surface in the
        // diagnostic log as "Unknown parameter: 'session.audio.
        // output.voice'" and we'll roll this back.
        // Phase 6F rollback — DO NOT send `audio.output.voice` on
        // the translations endpoint. The mid-2026 schema rebuild
        // kept all the OTHER parameter renames (input_audio_
        // transcription → audio.input.transcription, etc.) but
        // the translations endpoint still hard-rejects the voice
        // field exactly like it did before:
        //
        //   Server warning: Unknown parameter:
        //   'session.audio.output.voice'.
        //
        // and the socket dies on every handshake (see bug log
        // 2026-06-08 14:32). The `outputVoice` storage and the
        // Settings → AI Providers voice picker stay so the user's
        // preference round-trips and so providers WITH voice
        // support (Gemini Live, future Realtime endpoint) honour
        // it. We just can't forward it to the translations
        // endpoint until OpenAI ships voice support there.
        let outputBlock: [String: Any] = ["language": targetLanguageCode]

        // Phase 6E #2 — `session.audio.input.transcription.model` is
        // a REQUIRED field even when the user hasn't pinned a source
        // language. The previous build emitted the warning
        //   "Missing required parameter:
        //    'session.audio.input.transcription.model'"
        // and the server tore the socket down on every handshake
        // because the transcription block was completely omitted in
        // auto-detect mode. Now we always send it with a sane model
        // default; the language field is conditional on the user's
        // explicit pick (auto → omit, lets server pick).
        var transcriptionBlock: [String: Any] = [
            "model": Constants.API.openAIRealtimeTranscriptionModel
        ]
        if sourceLanguageCode != "auto" && !sourceLanguageCode.isEmpty {
            transcriptionBlock["language"] = sourceLanguageCode
            record("session.update pinning source=\(sourceLanguageCode) → \(targetLanguageCode)")
        }
        let audioBlock: [String: Any] = [
            "output": outputBlock,
            "input": ["transcription": transcriptionBlock]
        ]
        let session: [String: Any] = ["audio": audioBlock]
        let event: [String: Any] = [
            "type": "session.update",
            "session": session
        ]
        sendEventOnQueue(event)
    }

    /// Send a `conversation.item.create` with a system-role message
    /// pinning the target language. This works on the translations
    /// endpoint (the event type is in its accepted-types list) and is the
    /// most reliable way to force the output language since the bare
    /// `audio.output.language` hint is often ignored.
    private func sendSystemTargetLanguageOnQueue() {
        let languageName = TranslationLanguage.language(for: targetLanguageCode).name
        let item: [String: Any] = [
            "type": "message",
            "role": "system",
            "content": [
                [
                    "type": "input_text",
                    "text": Constants.Prompts.translationSystem(targetLanguage: languageName)
                ]
            ]
        ]
        let event: [String: Any] = [
            "type": "conversation.item.create",
            "item": item
        ]
        sendEventOnQueue(event)
    }

    /// Modality hint stub.
    ///
    /// HISTORY: we previously sent a follow-up `session.update` with
    /// `output_modalities: ["text"]` to try to stop the translations
    /// endpoint from generating audio when the user has selected iOS-
    /// Voice or Off mode. A live test on 2026-05-22 confirmed the
    /// server rejects the field outright:
    ///
    ///     Server warning: Unknown parameter: 'session.output_modalities'.
    ///
    /// The translations endpoint at `/v1/realtime/translations` does
    /// NOT accept any documented mechanism to suppress its audio
    /// output. The audio is generated regardless, the user is billed
    /// for it regardless, and the client just ignores it client-side.
    ///
    /// We keep the `wantServerAudioOutput` plumbing in place because:
    ///  - It's the right shape for when OpenAI eventually exposes a
    ///    text-only knob on this endpoint.
    ///  - `setWantServerAudioOutput` is still called externally from
    ///    `TranslationViewModel` (cheap no-op today).
    ///
    /// If OpenAI ships a supported field, replace the body of this
    /// function with the corresponding `session.update` send. Until
    /// then we intentionally do nothing so we don't pollute every
    /// session's diagnostics with a known-rejected probe.
    private func sendOutputModalityHintOnQueue() {
        // Intentionally a no-op — see comment above. The
        // `lastSentModalityHintWantedAudio` field is left here so it
        // tracks the intent locally without us actually emitting.
        lastSentModalityHintWantedAudio = wantServerAudioOutput
    }

    /// `transcription_session.update` is explicitly in the supported
    /// event-types list returned by the translations endpoint. We don't
    /// know its exact schema, but throwing the language at it via every
    /// plausible field name maximizes the chance that one is honored.
    /// Unknown fields are rejected as soft validation errors and ignored;
    /// known ones take effect.
    private func sendTranscriptionSessionUpdateOnQueue() {
        let languageName = TranslationLanguage.language(for: targetLanguageCode).name
        let event: [String: Any] = [
            "type": "transcription_session.update",
            "session": [
                "audio": [
                    "output": ["language": targetLanguageCode]
                ],
                "output_language": targetLanguageCode,
                "target_language": targetLanguageCode,
                "language": targetLanguageCode,
                "instructions": Constants.Prompts.translationSystem(targetLanguage: languageName)
            ]
        ]
        sendEventOnQueue(event)
    }

    /// Force a fresh session: drop any pending audio, tear the socket down
    /// gracefully, and let the auto-reconnect logic bring it back up. Used
    /// for the periodic 20-minute refresh and the drift-recovery path.
    func refreshSession(reason: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.record("Force-refreshing session: \(reason)")
            // Drop queued audio so the new session doesn't start with a
            // backlog of stale chunks that no longer belong to the current
            // conversation flow.
            self.audioQueue.removeAll(keepingCapacity: true)
            self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
        }
    }

    private func sendEventOnQueue(_ event: [String: Any]) {
        guard let webSocketTask = webSocketTask,
              let jsonData = try? JSONSerialization.data(withJSONObject: event),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }

        webSocketTask.send(.string(jsonString)) { [weak self] error in
            guard let error = error, let self = self else { return }
            self.serialQueue.async {
                self.record("WebSocket send error: \(error.localizedDescription)")
                self.teardownOnQueue(intent: .recoverable(.sendFailure), error: error)
            }
        }
    }

    // MARK: - Inbound message loop

    private func receiveMessageOnQueue() {
        guard let webSocketTask else { return }
        webSocketTask.receive { [weak self] result in
            guard let self = self else { return }
            self.serialQueue.async {
                switch result {
                case .success(let message):
                    self.lastMessageAt = Date()
                    self.handleMessage(message)
                    // Continue receiving only if we are still connected.
                    if case .connected = self.phase {
                        self.receiveMessageOnQueue()
                    } else if case .connecting = self.phase {
                        self.receiveMessageOnQueue()
                    }
                case .failure(let error):
                    self.record("Receive failed: \(error.localizedDescription)")
                    self.teardownOnQueue(intent: .recoverable(.socketClosed), error: error)
                }
            }
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text):
            parseEvent(text)
        case .data(let data):
            if let text = String(data: data, encoding: .utf8) {
                parseEvent(text)
            }
        @unknown default:
            break
        }
    }

    private func parseEvent(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        let type = json["type"] as? String

        // Track every observed event in diagnostics so unknown types surface
        // in the debug report rather than being silently dropped.
        switch type {
        case "session.created":
            // The socket is open, but the app's session.update has not been
            // acknowledged yet. Treating session.created as fully ready caused
            // duplicate "Connected" delegate callbacks and duplicate setup
            // messages after the subsequent session.updated event.
            record("Session created")

        case "session.updated":
            handleSessionReady()

        // Server-side transcription output (translation result).
        //
        // IMPORTANT: only listen to the ONE canonical event per channel.
        // We previously also handled `response.audio_transcript.delta`
        // and `response.output_text.delta` as fallback aliases — but the
        // translations endpoint sometimes emits BOTH the `session.*` AND
        // the `response.*` variants for the same content, which made the
        // text appear twice on screen.
        case "session.output_transcript.delta":
            if let delta = json["delta"] as? String,
               !isDuplicateOutputDelta(delta) {
                receivedTranscriptDeltas += 1
                publishHealth(quality: connectionQualityOnQueue(), event: "Output transcript")
                // Phase 9D — WebSocket-gap watchdog: stamp the
                // arrival timestamp + reset the "already logged"
                // flag so the next gap can be surfaced. Read by
                // `recordOutgoingAudioChunk` below.
                lastTranscriptDeltaAt = Date()
                wsGapLogged = false
                emit(outputTranscript: delta)
            }

        // Streaming translated audio — canonical event only, with
        // hash-based dedup in case the server re-sends a chunk.
        case "session.output_audio.delta":
            if let delta = json["delta"] as? String,
               let audioData = Data(base64Encoded: delta),
               !isDuplicateOutputAudio(audioData) {
                receivedOutputAudioChunks += 1
                publishHealth(quality: connectionQualityOnQueue(), event: "Output audio")
                emit(outputAudio: audioData)
            }

        // Speech-to-text on the input side — canonical event only.
        case "session.input_transcript.delta":
            if let delta = json["delta"] as? String,
               !isDuplicateInputDelta(delta) {
                receivedTranscriptDeltas += 1
                publishHealth(quality: connectionQualityOnQueue(), event: "Input transcript")
                emit(inputTranscript: delta)
                accumulateAndDetectInputLanguageOnQueue(delta)
            }

        // Aliases we intentionally IGNORE on the translations endpoint —
        // they duplicate the canonical `session.*` events above. Logged
        // at DEBUG so we can spot them in diagnostics if needed but they
        // don't affect the UI.
        case "response.audio_transcript.delta",
             "response.output_text.delta",
             "response.audio.delta",
             "response.output_audio.delta",
             "conversation.item.input_audio_transcription.delta",
             "conversation.item.input_audio_transcription.completed":
            #if DEBUG
            record("Ignoring duplicate-channel event: \(type ?? "?")")
            #endif
            break

        case "error":
            if let errorData = json["error"] as? [String: Any],
               let message = errorData["message"] as? String {
                handleServerErrorOnQueue(message: message, raw: errorData)
            }

        case .some(let unknown):
            #if DEBUG
            record("Unhandled realtime event: \(unknown)")
            #endif
        default:
            break
        }
    }

    /// Classify server-side error messages.
    ///
    /// The realtime API mixes three very different kinds of errors into the
    /// same `error` event channel:
    ///   1. **Fatal auth errors** — invalid API key, unauthorized.
    ///      → Tear down the session; user must fix the key.
    ///   2. **Session-fatal errors** — session expired, server overloaded.
    ///      → Reconnect.
    ///   3. **Recoverable validation warnings** — "Invalid value", "Unknown
    ///      field", rate-limit nags. The session stays alive on the server,
    ///      and the user shouldn't see "CONNECTION ERROR" because their
    ///      audio is still being processed.
    ///      → Log only; don't escalate the connection state.
    private func handleServerErrorOnQueue(message: String, raw: [String: Any]) {
        record("Realtime API error: \(message)")
        let normalized = message.lowercased()
        let errorType = (raw["type"] as? String)?.lowercased() ?? ""
        let errorCode = (raw["code"] as? String)?.lowercased() ?? ""

        if normalized.contains("api key")
            || normalized.contains("authentication")
            || normalized.contains("unauthorized")
            || errorCode.contains("invalid_api_key") {
            // Fatal auth.
            emit(state: .invalidAPIKey)
            emit(error: .apiKeyMissing)
            teardownOnQueue(intent: .recoverable(.invalidAPIKey), error: AppError.apiKeyMissing)
            return
        }

        if normalized.contains("session expired")
            || normalized.contains("session not found")
            || errorType.contains("session_expired") {
            // Session needs a fresh connection.
            teardownOnQueue(intent: .recoverable(.socketClosed), error: AppError.apiError(message))
            return
        }

        // Everything else (validation warnings, schema errors, soft
        // rate-limit nags) is recoverable. Surface it via diagnostics, but
        // do NOT flip the connection state to .error — the session is still
        // live and processing our audio.
        publishHealth(quality: connectionQualityOnQueue(), event: "Server warning: \(message.prefix(80))")
    }

    private func handleSessionReady() {
        guard !hasHandledSessionReady else {
            record("Duplicate session.ready ignored")
            return
        }
        hasHandledSessionReady = true
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil

        phase = .connected
        reconnectAttempts = 0
        consecutiveHeartbeatFailures = 0
        sessionStartedAt = Date()
        record("Realtime session configured for \(targetLanguageCode)")
        // Triple-strategy to force the target language:
        // 1. session.update already sent `audio.output.language`
        // 2. transcription_session.update tries every plausible field name
        // 3. conversation.item.create injects a strict system prompt
        sendTranscriptionSessionUpdateOnQueue()
        sendSystemTargetLanguageOnQueue()
        // Cost optimization: if the caller has indicated they don't
        // need server-streamed audio (e.g. user is in iOS-Voice or Off
        // mode), tell the server to skip generating it. This goes out
        // AFTER the language hint so the latter is already committed
        // even if the modality field is rejected as unknown — see the
        // commentary in `sendOutputModalityHintOnQueue` for why this
        // ordering matters.
        lastSentModalityHintWantedAudio = nil
        sendOutputModalityHintOnQueue()
        publishHealth(quality: .good, event: "Connected", force: true)
        startHeartbeatOnQueue()
        schedulePeriodicRefreshOnQueue()
        drainAudioQueueOnQueue()
        emit(state: .connected)
        emit(didConnect: ())
    }

    private func schedulePeriodicRefreshOnQueue() {
        periodicRefreshWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.serialQueue.async {
                // Only refresh if still connected AND we've been connected
                // for the full window (avoids cascading refreshes after a
                // reconnect).
                guard case .connected = self.phase else { return }
                guard let started = self.sessionStartedAt,
                      Date().timeIntervalSince(started) >= Constants.API.periodicSessionRefreshSeconds else {
                    self.schedulePeriodicRefreshOnQueue()
                    return
                }
                self.record("Periodic session refresh (20 min elapsed)")
                self.audioQueue.removeAll(keepingCapacity: true)
                self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
            }
        }
        periodicRefreshWorkItem = item
        serialQueue.asyncAfter(
            deadline: .now() + Constants.API.periodicSessionRefreshSeconds,
            execute: item
        )
    }

    // MARK: - Audio queue

    private func enqueueAudioDataOnQueue(_ data: Data) {
        let chunk = BufferedAudioChunk(sequence: nextAudioSequence, createdAt: Date(), data: data)
        nextAudioSequence += 1
        audioQueue.append(chunk)
        expireAudioQueueOnQueue()

        while audioQueue.count > Constants.API.maxBufferedAudioChunks {
            audioQueue.removeFirst()
            droppedAudioChunks += 1
        }

        if audioQueue.count > 0 {
            publishHealth(quality: phase == .connected ? connectionQualityOnQueue() : .reconnecting, event: "Buffering audio")
        }
    }

    private func expireAudioQueueOnQueue() {
        let cutoff = Date().addingTimeInterval(-Constants.API.audioChunkExpirationSeconds)
        let originalCount = audioQueue.count
        audioQueue.removeAll { $0.createdAt < cutoff }
        droppedAudioChunks += max(0, originalCount - audioQueue.count)
    }

    private func drainAudioQueueOnQueue() {
        guard case .connected = phase,
              !isDrainingAudioQueue,
              let webSocketTask else { return }
        expireAudioQueueOnQueue()
        guard !audioQueue.isEmpty else {
            publishHealth(quality: connectionQualityOnQueue(), event: "Audio queue clear")
            return
        }

        isDrainingAudioQueue = true
        let chunk = audioQueue.removeFirst()
        // Translations endpoint uses `session.input_audio_buffer.append`.
        let event: [String: Any] = [
            "type": "session.input_audio_buffer.append",
            "audio": chunk.data.base64EncodedString()
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: event),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            isDrainingAudioQueue = false
            drainAudioQueueOnQueue()
            return
        }

        webSocketTask.send(.string(jsonString)) { [weak self] error in
            guard let self = self else { return }
            self.serialQueue.async {
                self.isDrainingAudioQueue = false
                if let error = error {
                    self.audioQueue.insert(chunk, at: 0)
                    self.record("Audio chunk \(chunk.sequence) send failed: \(error.localizedDescription)")
                    self.teardownOnQueue(intent: .recoverable(.sendFailure), error: error)
                } else {
                    self.sentAudioChunks += 1
                    self.lastAudioSentAt = Date()
                    if self.sentAudioChunks == 1 || self.sentAudioChunks % 20 == 0 {
                        self.publishHealth(quality: self.connectionQualityOnQueue(), event: "Sent audio \(self.sentAudioChunks)")
                    }
                    // Phase 9D — WebSocket-gap watchdog. If
                    // we're still sending audio but the server
                    // hasn't emitted a transcript delta for >2 s,
                    // log ONE diagnostic line so the user can
                    // correlate the freeze. We only log once per
                    // gap; `wsGapLogged` resets on the next
                    // delta arrival.
                    if !self.wsGapLogged,
                       self.lastTranscriptDeltaAt != .distantPast {
                        let silentMs = Int(Date().timeIntervalSince(self.lastTranscriptDeltaAt) * 1000)
                        if silentMs > 2000 {
                            self.wsGapLogged = true
                            // OpenAIRealtimeService has no
                            // Combine diagnostic subject (unlike
                            // IFlytek/Gemini/Groq) — NSLog
                            // matches Phase 9B audio-telemetry
                            // and surfaces in Console.app.
                            NSLog("[ws-gap] no transcript delta for \(silentMs)ms while audio still flowing (sentChunks=\(self.sentAudioChunks))")
                        }
                    }
                    self.drainAudioQueueOnQueue()
                }
            }
        }
    }

    // MARK: - Heartbeat

    private func startHeartbeatOnQueue() {
        heartbeatWorkItem?.cancel()
        heartbeatGeneration &+= 1
        scheduleHeartbeatOnQueue(generation: heartbeatGeneration)
    }

    private func scheduleHeartbeatOnQueue(generation: Int) {
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.serialQueue.async {
                guard self.heartbeatGeneration == generation,
                      case .connected = self.phase else { return }
                self.sendHeartbeatOnQueue(generation: generation)
            }
        }
        heartbeatWorkItem = item
        serialQueue.asyncAfter(
            deadline: .now() + Constants.API.heartbeatIntervalSeconds,
            execute: item
        )
    }

    private func sendHeartbeatOnQueue(generation: Int) {
        guard let webSocketTask else { return }
        let sentAt = Date()
        lastHeartbeatSentAt = sentAt

        // Use the WebSocket-level ping frame (RFC 6455 control frame). The
        // OpenAI realtime API validates incoming event types strictly and
        // does *not* accept application-level "ping" JSON events. Our
        // proof-of-life fallback for VPNs that strip control frames is the
        // `sawRecentInbound` check below — any input_transcript or
        // output_audio delta within the heartbeat window counts as alive.
        webSocketTask.sendPing { [weak self] error in
            guard let self = self else { return }
            self.serialQueue.async {
                guard self.heartbeatGeneration == generation else { return }

                let timeSinceLastInbound = Date().timeIntervalSince(self.lastMessageAt)
                let sawRecentInbound = timeSinceLastInbound < Constants.API.heartbeatTimeoutSeconds

                if let error = error {
                    if sawRecentInbound {
                        // WS ping failed but we have *recent* inbound traffic
                        // anyway (typical on VPNs that drop control frames).
                        // Don't count this as a failure.
                        self.publishHealth(quality: self.connectionQualityOnQueue(), event: "Heartbeat (ws ping dropped, inbound ok)")
                        self.consecutiveHeartbeatFailures = 0
                    } else {
                        self.consecutiveHeartbeatFailures += 1
                        self.record("Heartbeat failed: \(error.localizedDescription)")
                    }
                } else {
                    self.latestLatencyMs = Int(Date().timeIntervalSince(sentAt) * 1_000)
                    self.consecutiveHeartbeatFailures = 0
                    self.publishHealth(quality: self.connectionQualityOnQueue(), event: "Heartbeat ok")
                }

                let hasRecentAudioWithoutServerActivity = self.lastAudioSentAt > self.lastMessageAt
                let waitingForTranslation = hasRecentAudioWithoutServerActivity
                    && Date().timeIntervalSince(self.lastAudioSentAt) > Constants.API.frozenSessionTimeoutSeconds

                if self.consecutiveHeartbeatFailures >= Constants.API.heartbeatFailureThreshold
                    || waitingForTranslation {
                    self.record("Heartbeat: forcing reconnect (failures=\(self.consecutiveHeartbeatFailures), waiting=\(waitingForTranslation))")
                    self.teardownOnQueue(intent: .recoverable(.heartbeatLost), error: nil)
                    return
                }

                self.scheduleHeartbeatOnQueue(generation: generation)
            }
        }
    }

    // MARK: - Input language detection
    //
    // OpenAI's realtime translation endpoint streams the source-side
    // transcript as `session.input_transcript.delta` events but never
    // tells us what language it detected on the input side. To keep the
    // header's "Detected: X" indicator live across mid-conversation
    // language switches, we run on-device NLLanguageRecognizer over the
    // accumulating source transcript ourselves.
    //
    // Buffer grows with every input delta. Once it crosses
    // `inputDetectionMinChars`, we run detection and reset. If detection
    // fails (confidence too low) we keep accumulating and try again at
    // the next delta. A hard cap of `inputDetectionMaxChars` forces a
    // flush so very long pause-free utterances don't make the buffer
    // unbounded.
    private func accumulateAndDetectInputLanguageOnQueue(_ delta: String) {
        inputDetectionBuffer.append(delta)
        // Trim from the front if we hit the cap — keep the most-recent
        // chars so detection reflects what the speaker is currently
        // saying, not what they said 30 seconds ago.
        if inputDetectionBuffer.count > inputDetectionMaxChars {
            let overflow = inputDetectionBuffer.count - inputDetectionMaxChars
            inputDetectionBuffer.removeFirst(overflow)
        }
        guard inputDetectionBuffer.count >= inputDetectionMinChars else { return }
        if let detected = LanguageDetector.detect(inputDetectionBuffer) {
            emit(detectedSourceLanguage: detected)
            inputDetectionBuffer.removeAll(keepingCapacity: true)
        }
    }

    // MARK: - Duplicate-delta suppression

    private func isDuplicateOutputDelta(_ text: String) -> Bool {
        return registerDelta(text, in: &recentOutputDeltas)
    }

    private func isDuplicateInputDelta(_ text: String) -> Bool {
        return registerDelta(text, in: &recentInputDeltas)
    }

    /// Audio chunk dedup using a hash-only ring buffer. Two consecutive
    /// chunks with identical bytes are almost certainly a server-side
    /// re-emit of the same content — comparing hashes is much faster than
    /// `Data == Data` and bounds memory.
    private func isDuplicateOutputAudio(_ data: Data) -> Bool {
        let now = Date()
        let cutoff = now.addingTimeInterval(-dedupWindowSeconds)
        recentOutputAudioHashes.removeAll { $0.at < cutoff }

        let hash = data.hashValue
        let isDuplicate = recentOutputAudioHashes.contains { $0.hash == hash }
        recentOutputAudioHashes.append((hash: hash, at: now))
        if recentOutputAudioHashes.count > dedupBufferSize {
            recentOutputAudioHashes.removeFirst(recentOutputAudioHashes.count - dedupBufferSize)
        }
        if isDuplicate {
            record("Duplicate audio chunk suppressed (\(data.count) bytes)")
        }
        return isDuplicate
    }

    /// Returns true if `text` has been seen within the dedup window. Either
    /// way, records this delta so future matches can be detected. Trims
    /// the buffer at `dedupBufferSize`.
    ///
    /// Uses NORMALIZED comparison (case-folded, whitespace + punctuation
    /// stripped) so the same content arriving with cosmetic differences
    /// (leading space, trailing period, capitalization tweaks from
    /// different event channels) is still recognized as a duplicate.
    private func registerDelta(_ text: String, in buffer: inout [(text: String, at: Date)]) -> Bool {
        let now = Date()
        let cutoff = now.addingTimeInterval(-dedupWindowSeconds)
        buffer.removeAll { $0.at < cutoff }

        let normalized = Self.normalizeForDedup(text)
        // Empty after normalization (e.g. just punctuation) — let it pass.
        guard !normalized.isEmpty else {
            buffer.append((text: normalized, at: now))
            return false
        }

        let isDuplicate = buffer.contains { $0.text == normalized }
        buffer.append((text: normalized, at: now))
        if buffer.count > dedupBufferSize {
            buffer.removeFirst(buffer.count - dedupBufferSize)
        }
        if isDuplicate {
            record("Duplicate transcript delta suppressed (\(text.prefix(40)))")
        }
        return isDuplicate
    }

    /// Strip cosmetic differences so "Is that bad Yes." and
    /// " Is that bad Yes" collapse to the same key.
    private static func normalizeForDedup(_ text: String) -> String {
        let stripped = text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
        return stripped
    }

    // MARK: - Quality

    private func connectionQualityOnQueue() -> ConnectionQuality {
        guard case .connected = phase else { return .offline }
        guard let latestLatencyMs else { return .good }

        if latestLatencyMs < 450 && audioQueue.count < 8 {
            return .excellent
        }

        if latestLatencyMs < (chinaNetworkModeEnabled ? 1_500 : 900) && audioQueue.count < 30 {
            return .good
        }

        return .degraded
    }

    // MARK: - Delegate dispatch (always MainActor)
    //
    // We use `Task { @MainActor in ... }` instead of DispatchQueue.main.async
    // because the call has to enter MainActor's *isolation domain* (not just
    // run on the main thread) for the @MainActor-isolated delegate methods
    // to be callable directly. That lets the delegate methods read/write
    // @Published state immediately, saving one frame per transcript delta
    // on the way to the screen — measurable as "text catching up to audio".

    private func emit(state: APIConnectionState) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didChangeConnectionState: state)
        }
    }

    private func emit(error: AppError) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didEncounterError: error)
        }
    }

    private func emit(didConnect: Void) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidConnect(self)
        }
    }

    private func emit(disconnect error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidDisconnect(self, error: error)
        }
    }

    private func emit(outputTranscript text: String) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveOutputTranscript: text, phase: .delta, sessionID: eventSessionID)
        }
    }

    private func emit(inputTranscript text: String) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveInputTranscript: text, phase: .delta, sessionID: eventSessionID)
        }
    }

    private func emit(outputAudio data: Data) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveOutputAudio: data)
        }
    }
    private func emit(detectedSourceLanguage code: String) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didDetectSourceLanguage: code)
        }
    }

    /// Force = true bypasses the throttle (used for state changes the UI
    /// needs immediately, e.g. connect/disconnect/quality flip). All
    /// per-chunk traffic should call this with force=false — it will be
    /// dropped if a publish happened within the last
    /// `healthPublishMinIntervalSeconds`.
    ///
    /// The previous version had an escape hatch ("publish anyway if queue
    /// depth changed") but the queue oscillates 0↔1 on every chunk, so that
    /// escape hatch fired ~30× per second and the SwiftUI tree kept getting
    /// invalidated. Now it is a pure time-based throttle.
    private func publishHealth(quality: ConnectionQuality, event: String, force: Bool = false) {
        let now = Date()
        if !force {
            if now.timeIntervalSince(lastPublishedHealthAt) < healthPublishMinIntervalSeconds {
                return
            }
        }
        lastPublishedHealthAt = now

        let health = RealtimeConnectionHealth(
            quality: quality,
            latencyMs: latestLatencyMs,
            queuedAudioChunks: audioQueue.count,
            droppedAudioChunks: droppedAudioChunks,
            reconnectAttempts: reconnectAttempts,
            lastEventDescription: event,
            sentAudioChunks: sentAudioChunks,
            receivedOutputAudioChunks: receivedOutputAudioChunks,
            receivedTranscriptDeltas: receivedTranscriptDeltas
        )
        lastPublishedHealth = health

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didUpdateHealth: health)
        }
    }

    private func record(_ message: String) {
        #if DEBUG
        print("[Realtime] \(ISO8601DateFormatter().string(from: Date())) \(message)")
        #endif
    }

}

extension OpenAIRealtimeService: URLSessionWebSocketDelegate {
    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        serialQueue.async { [weak self] in
            guard let self = self, webSocketTask === self.webSocketTask else { return }
            self.sendSessionUpdateOnQueue()
            self.receiveMessageOnQueue()
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            guard webSocketTask === self.webSocketTask else { return }
            // Only react if we still think we're connected/connecting; if
            // teardownOnQueue already ran, this is just the OS cleaning up.
            switch self.phase {
            case .connected, .connecting:
                self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
            case .idle, .disconnected:
                break
            }
        }
    }
}

private struct BufferedAudioChunk {
    let sequence: Int
    let createdAt: Date
    let data: Data
}

// MARK: - GeminiRealtimeService
//
// Implements the Google Gemini Live API (BidiGenerateContent). Key
// protocol differences from OpenAI realtime:
//
//   * Auth: API key as URL query param (NOT Bearer header).
//   * Audio input: 16 kHz PCM16 mono (vs OpenAI 24 kHz). We resample
//     inside this service.
//   * Audio output: 24 kHz PCM16 mono (matches OpenAI — playback works
//     without resampling).
//   * Event schema: nested `setup` / `realtimeInput` / `serverContent`
//     payloads. NOT the OpenAI session/conversation event vocabulary.
//   * Voice: included in the initial `setup` message; cannot be changed
//     mid-session (would require a refresh).
//   * No native session refresh — to "reset context" we disconnect and
//     reconnect.
//
// Docs: https://ai.google.dev/gemini-api/docs/multimodal-live
final class GeminiRealtimeService: NSObject, RealtimeTranslationProvider {

    let providerID: RealtimeProviderID = .gemini

    weak var delegate: RealtimeTranslationDelegate?
    private(set) var targetLanguageCode: String
    private(set) var sessionIdentity = UUID()

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var apiKey: String?
    private var outputVoice: String = "Aoede"
    private var reconnectAttempts = 0
    private var phase: Phase = .idle
    private var sessionGeneration = 0
    private var pendingTimeoutWorkItem: DispatchWorkItem?
    private var pendingReconnectWorkItem: DispatchWorkItem?
    private var audioQueue: [BufferedAudioChunk] = []
    private var nextAudioSequence = 0
    private var droppedAudioChunks = 0
    private var sentAudioChunks = 0
    private var receivedOutputAudioChunks = 0
    private var receivedTranscriptDeltas = 0
    private var isDrainingAudioQueue = false
    private var chinaNetworkModeEnabled = true
    private var setupComplete = false

    private let serialQueue = DispatchQueue(label: "com.speechkey.gemini")
    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.speechkey.gemini.delegate"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let converter = AudioFormatConverter.shared

    /// Free-form diagnostic events surfaced into the global diagnostics
    /// store. Used when we need to log *what we sent* and *why the server
    /// closed* so the user's debug report shows the actual reason for a
    /// Gemini-specific failure (close-code + close-reason are otherwise
    /// invisible).
    let diagnosticSubject = PassthroughSubject<String, Never>()

    /// Index into `Constants.API.geminiModelCandidates`. When the server
    /// RSTs us right after setup (Google's "no access" signal), we rotate
    /// to the next model on the next connect attempt.
    private var currentModelCandidateIndex = 0
    private var modelCandidateExhausted = false

    private enum Phase: Equatable {
        case idle
        case connecting(generation: Int)
        case connected
        case disconnected
    }

    init(targetLanguageCode: String) {
        self.targetLanguageCode = targetLanguageCode
        super.init()
    }

    // MARK: - Provider protocol

    func configure(apiKey: String) {
        serialQueue.async { [weak self] in
            self?.apiKey = apiKey
        }
    }

    func updateTargetLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.targetLanguageCode != code
            self.targetLanguageCode = code
            if didChange, case .connected = self.phase {
                self.audioQueue.removeAll(keepingCapacity: true)
                self.record("Target language changed → reconnect")
                self.teardownAndScheduleReconnect()
            }
        }
    }

    func setVoice(_ voice: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.outputVoice != voice
            self.outputVoice = voice
            if didChange, case .connected = self.phase {
                self.audioQueue.removeAll(keepingCapacity: true)
                self.record("Voice changed → reconnect")
                self.teardownAndScheduleReconnect()
            }
        }
    }

    func setChinaNetworkModeEnabled(_ isEnabled: Bool) {
        serialQueue.async { [weak self] in
            self?.chinaNetworkModeEnabled = isEnabled
        }
    }

    func connect() {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            // User-initiated fresh connect → reset the model fallback
            // sequence so we try the preferred model first again.
            self.currentModelCandidateIndex = 0
            self.modelCandidateExhausted = false
            self.beginConnectOnQueue(isReconnect: false)
        }
    }

    func disconnect() {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.cancelAllWorkItems()
            self.tearDownSocketOnQueue()
            self.phase = .idle
            self.emit(state: .idle)
            self.emit(disconnect: nil)
            self.publishHealth(quality: .offline, event: "Disconnected", force: true)
        }
    }

    func sendAudioData(_ data: Data) {
        // Resample from our capture pipeline's 24 kHz to Gemini's 16 kHz.
        guard let resampled = converter.resamplePCM16Mono(
            data,
            from: Constants.Audio.sampleRate,
            to: Constants.API.geminiInputSampleRate
        ) else { return }

        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.enqueueAudioDataOnQueue(resampled)
            self.drainAudioQueueOnQueue()
        }
    }

    func refreshSession(reason: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.record("Refreshing Gemini session: \(reason)")
            self.audioQueue.removeAll(keepingCapacity: true)
            self.teardownAndScheduleReconnect()
        }
    }

    // MARK: - Connect lifecycle

    private func beginConnectOnQueue(isReconnect: Bool) {
        guard let apiKey = apiKey else {
            emit(state: .invalidAPIKey)
            emit(error: .apiKeyMissing)
            return
        }
        if case .connecting = phase { return }
        if case .connected = phase {
            emit(state: .connected)
            return
        }

        cancelAllWorkItems()
        tearDownSocketOnQueue()
        if !isReconnect {
            reconnectAttempts = 0
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration
        sessionIdentity = UUID()
        phase = .connecting(generation: generation)
        setupComplete = false

        if reconnectAttempts == 0 {
            emit(state: .connecting)
        } else {
            emit(state: .reconnecting(attempt: reconnectAttempts))
        }
        publishHealth(quality: reconnectAttempts == 0 ? .degraded : .reconnecting, event: "Connecting Gemini", force: true)

        // URL-encode the API key. Google API keys typically contain only
        // [A-Za-z0-9_-] but it's defensive to encode in case the user
        // pasted something with whitespace or unusual chars.
        let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        let urlString = "\(Constants.API.geminiBaseURL)?key=\(encodedKey)"
        guard let url = URL(string: urlString) else {
            phase = .disconnected
            emit(state: .serverUnreachable)
            return
        }
        diagnosticSubject.send("Gemini URL host=\(url.host ?? "?") path=\(url.path) keyLen=\(apiKey.count)")

        record("Opening Gemini Live websocket (generation \(generation))")
        var request = URLRequest(url: url)
        request.timeoutInterval = Constants.API.connectionTimeoutSeconds
        // Belt-and-braces auth: the API key is in the URL query param
        // (the documented method) AND in the `x-goog-api-key` header
        // (the form REST APIs accept). Some Google endpoints honor only
        // one; sending both costs nothing and rules out one variable.
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        // NOTE: Do NOT set an Origin header. We tried setting
        // `Origin: https://aistudio.google.com` and Google's endpoint
        // promptly stopped completing the WebSocket upgrade entirely.

        let session = URLSession(configuration: .default, delegate: self, delegateQueue: delegateQueue)
        urlSession = session
        webSocketTask = session.webSocketTask(with: request)
        webSocketTask?.resume()

        // Per-attempt timeout.
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.serialQueue.async {
                guard case .connecting(let g) = self.phase, g == generation else { return }
                self.record("Gemini connect timeout")
                self.teardownAndScheduleReconnect()
            }
        }
        pendingTimeoutWorkItem = timeoutItem
        serialQueue.asyncAfter(deadline: .now() + Constants.API.connectionTimeoutSeconds, execute: timeoutItem)
    }

    private func tearDownSocketOnQueue() {
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        setupComplete = false
    }

    private func cancelAllWorkItems() {
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
    }

    private func teardownAndScheduleReconnect() {
        cancelAllWorkItems()
        tearDownSocketOnQueue()
        phase = .disconnected
        emit(disconnect: nil)

        // Stop retrying once we've exhausted all model candidates — the
        // error is on the user's project side and reconnecting won't fix
        // it. The error state and message were already emitted in
        // `advanceModelCandidate`.
        if modelCandidateExhausted {
            diagnosticSubject.send("Gemini: not reconnecting — model candidates exhausted")
            return
        }

        reconnectAttempts += 1
        let attemptForUser = min(reconnectAttempts, Constants.API.reconnectVisibleAttemptCount)
        emit(state: .reconnecting(attempt: attemptForUser))
        publishHealth(quality: .reconnecting, event: "Reconnecting Gemini", force: true)

        let exp = pow(2.0, Double(reconnectAttempts - 1)) * Constants.API.reconnectMinDelaySeconds
        let cap = Constants.API.reconnectMaxDelaySeconds
        let jitter = Double.random(in: 0...(chinaNetworkModeEnabled ? Constants.API.reconnectJitterSecondsChina : Constants.API.reconnectJitterSecondsStandard))
        let delay = min(cap, exp) + jitter

        let item = DispatchWorkItem { [weak self] in
            self?.serialQueue.async { self?.beginConnectOnQueue(isReconnect: true) }
        }
        pendingReconnectWorkItem = item
        serialQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Setup payload

    private func sendSetupOnQueue() {
        let languageName = TranslationLanguage.language(for: targetLanguageCode).name
        let systemPrompt = Constants.Prompts.translationSystem(targetLanguage: languageName)

        // MINIMAL setup: only the absolutely required fields. We learned
        // empirically that any extra field on the v1beta endpoint causes
        // a silent TCP RST from the server (no close frame, no error
        // message) — making "what broke" impossible to diagnose. So we
        // strip down to model + responseModalities + systemInstruction,
        // matching the Google WebSocket get-started page example.
        // speechConfig + audio transcriptions can be added back one at a
        // time once base connectivity is confirmed.
        let modelName = currentModelCandidate
        let config: [String: Any] = [
            "model": modelName,
            "responseModalities": ["AUDIO"],
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ]
        ]
        let payload: [String: Any] = ["config": config]
        diagnosticSubject.send("Gemini setup: model=\(modelName) (candidate \(currentModelCandidateIndex + 1)/\(Constants.API.geminiModelCandidates.count)), voice=\(outputVoice) (deferred), sysPromptChars=\(systemPrompt.count)")
        sendJSONOnQueue(payload)
    }

    private var currentModelCandidate: String {
        let candidates = Constants.API.geminiModelCandidates
        guard !candidates.isEmpty else { return "models/gemini-2.0-flash-exp" }
        let safeIndex = min(currentModelCandidateIndex, candidates.count - 1)
        return candidates[safeIndex]
    }

    /// Move to the next model candidate. If we've exhausted the list,
    /// surface a clearer error to the user via the connection state and
    /// stop retrying — manual intervention required (enable Live API on
    /// the Google project, add billing, or use a different account).
    private func advanceModelCandidate() {
        let candidates = Constants.API.geminiModelCandidates
        if currentModelCandidateIndex + 1 < candidates.count {
            currentModelCandidateIndex += 1
            diagnosticSubject.send("Gemini rotating to next model candidate: \(currentModelCandidate)")
        } else {
            modelCandidateExhausted = true
            diagnosticSubject.send("Gemini exhausted all \(candidates.count) model candidates with POSIX 57 RST. This is Google's signature for 'no project access'. Required: 1) Generative Language API enabled on the Google Cloud project, 2) billing active, 3) the API key belongs to that same project. Verify at console.cloud.google.com/apis.")
            // Surface to the user via state. Disconnect cleanly so the
            // app stops retrying — manual intervention required.
            let userMessage = "Gemini Live nicht erreichbar. Ihr Google Cloud Projekt benötigt: 1) Generative Language API aktiviert, 2) Billing aktiv, 3) API Key aus demselben Projekt. Öffnen Sie console.cloud.google.com und prüfen Sie die Einstellungen."
            emit(state: .error(userMessage))
            emit(error: .apiError("Gemini Live API not accessible: tried \(candidates.count) model variants (\(candidates.joined(separator: ", "))), all rejected by the server with POSIX 57 RST. Action: enable Generative Language API in Google Cloud Console (console.cloud.google.com/apis/library/generativelanguage.googleapis.com), confirm billing is active, and verify your API key belongs to that same project. Switch to the OpenAI provider in Settings to continue using the app."))
        }
    }

    // MARK: - Outbound

    /// Serialize a JSON payload for Gemini.
    ///
    /// Defensive: some Google middleboxes have been observed to reject
    /// payloads where forward slashes inside string values are escaped as
    /// `\/` (this is permitted by the JSON spec but uncommon). Swift's
    /// `JSONSerialization` does NOT escape `/` by default, but to rule
    /// the issue out completely we unconditionally strip any `\/`
    /// occurrence after serialization. Costs ~microseconds, prevents one
    /// confounding variable from contributing to the POSIX 57 RST.
    private func serializeForGemini(_ payload: [String: Any]) -> String? {
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: json, encoding: .utf8) else {
            return nil
        }
        return str.replacingOccurrences(of: "\\/", with: "/")
    }

    private func sendJSONOnQueue(_ payload: [String: Any]) {
        guard let task = webSocketTask,
              let str = serializeForGemini(payload) else { return }
        task.send(.string(str)) { [weak self] error in
            guard let error = error, let self = self else { return }
            self.serialQueue.async {
                self.record("Gemini send error: \(error.localizedDescription)")
                self.teardownAndScheduleReconnect()
            }
        }
    }

    // MARK: - Audio queue

    private func enqueueAudioDataOnQueue(_ data: Data) {
        let chunk = BufferedAudioChunk(sequence: nextAudioSequence, createdAt: Date(), data: data)
        nextAudioSequence += 1
        audioQueue.append(chunk)
        while audioQueue.count > Constants.API.maxBufferedAudioChunks {
            audioQueue.removeFirst()
            droppedAudioChunks += 1
        }
    }

    private func drainAudioQueueOnQueue() {
        guard case .connected = phase, setupComplete, !isDrainingAudioQueue,
              let task = webSocketTask else { return }
        guard !audioQueue.isEmpty else { return }

        isDrainingAudioQueue = true
        let chunk = audioQueue.removeFirst()

        // Per docs (verified May 2026): the realtimeInput payload uses an
        // `audio` OBJECT, not the older `mediaChunks` ARRAY. The latter
        // was the v1alpha form which v1beta no longer accepts.
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "data": chunk.data.base64EncodedString(),
                    "mimeType": "audio/pcm;rate=\(Int(Constants.API.geminiInputSampleRate))"
                ]
            ]
        ]
        guard let str = serializeForGemini(payload) else {
            isDrainingAudioQueue = false
            drainAudioQueueOnQueue()
            return
        }
        task.send(.string(str)) { [weak self] error in
            guard let self = self else { return }
            self.serialQueue.async {
                self.isDrainingAudioQueue = false
                if let error = error {
                    self.audioQueue.insert(chunk, at: 0)
                    self.record("Gemini audio send failed: \(error.localizedDescription)")
                    self.teardownAndScheduleReconnect()
                } else {
                    self.sentAudioChunks += 1
                    if self.sentAudioChunks == 1 || self.sentAudioChunks % 20 == 0 {
                        self.publishHealth(quality: .good, event: "Gemini sent audio \(self.sentAudioChunks)")
                    }
                    self.drainAudioQueueOnQueue()
                }
            }
        }
    }

    // MARK: - Inbound

    private func receiveMessageOnQueue() {
        guard let task = webSocketTask else { return }
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.serialQueue.async {
                switch result {
                case .success(let message):
                    self.handleMessage(message)
                    self.receiveMessageOnQueue()
                case .failure(let error):
                    let nsError = error as NSError
                    let context = "domain=\(nsError.domain), code=\(nsError.code), desc=\(nsError.localizedDescription)"
                    self.record("Gemini receive failed: \(context)")
                    self.diagnosticSubject.send("Gemini receive failure: \(context)")

                    // If the server killed the connection right after our
                    // setup (POSIX 57 RST with no setupComplete observed),
                    // it's Google's signature for "this model isn't
                    // available to your project". Rotate to the next
                    // candidate so the user doesn't have to manually pick.
                    let isAccessSignature = nsError.domain == NSPOSIXErrorDomain
                        && nsError.code == 57
                        && !self.setupComplete
                    if isAccessSignature {
                        self.advanceModelCandidate()
                    }

                    self.teardownAndScheduleReconnect()
                }
            }
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text):
            parseEvent(text)
        case .data(let data):
            // Some Gemini message variants come as binary.
            if let text = String(data: data, encoding: .utf8) {
                parseEvent(text)
            }
        @unknown default:
            break
        }
    }

    private func parseEvent(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            diagnosticSubject.send("Gemini: received non-JSON message (\(text.prefix(120)))")
            return
        }

        // ALWAYS log the top-level keys of any received message during the
        // pre-setupComplete phase. The most common Gemini failure mode is
        // an `error` event arriving right before the connection closes —
        // surfacing it tells us exactly why the server rejected setup.
        if !setupComplete {
            let keys = Array(json.keys).sorted().joined(separator: ", ")
            diagnosticSubject.send("Gemini pre-setup message keys: [\(keys)]")
            // If there's an error, capture it verbatim.
            if let err = json["error"] as? [String: Any] {
                let msg = (err["message"] as? String) ?? "(no message)"
                let code = (err["code"] as? Int).map(String.init) ?? "(no code)"
                let status = (err["status"] as? String) ?? "(no status)"
                diagnosticSubject.send("Gemini error event: code=\(code) status=\(status) message=\"\(msg.prefix(200))\"")
            }
        }

        // Mark session as ready on the FIRST server signal — older Live API
        // versions sent an explicit `setupComplete`; newer ones (v1beta,
        // May 2026 docs) just start delivering serverContent right away.
        // Either is a valid "we're connected and processing" signal.
        if !setupComplete {
            let isReadySignal = json["setupComplete"] != nil
                || json["serverContent"] != nil
                || json["usageMetadata"] != nil
            if isReadySignal {
                pendingTimeoutWorkItem?.cancel()
                pendingTimeoutWorkItem = nil
                phase = .connected
                setupComplete = true
                reconnectAttempts = 0
                record("Gemini session ready (\(json["setupComplete"] != nil ? "setupComplete" : "first content"))")
                publishHealth(quality: .good, event: "Gemini connected", force: true)
                emit(state: .connected)
                emit(didConnect: ())
                drainAudioQueueOnQueue()
                // Fall through so the first serverContent (if that's what
                // triggered ready) still gets parsed below.
            }
        }
        if json["setupComplete"] != nil {
            return
        }

        // serverContent — modelTurn parts contain audio + text.
        if let content = json["serverContent"] as? [String: Any] {
            if let modelTurn = content["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = part["inlineData"] as? [String: Any],
                       let dataB64 = inline["data"] as? String,
                       let audioData = Data(base64Encoded: dataB64) {
                        receivedOutputAudioChunks += 1
                        publishHealth(quality: .good, event: "Gemini output audio")
                        emit(outputAudio: audioData)
                    }
                    if let textPart = part["text"] as? String, !textPart.isEmpty {
                        receivedTranscriptDeltas += 1
                        publishHealth(quality: .good, event: "Gemini output text")
                        emit(outputTranscript: textPart)
                    }
                }
            }
            // Input transcription (when enabled in setup).
            if let inputTr = content["inputTranscription"] as? [String: Any],
               let text = inputTr["text"] as? String, !text.isEmpty {
                emit(inputTranscript: text)
            }
            // Output transcription — Gemini's TTS-aligned transcript stream.
            if let outputTr = content["outputTranscription"] as? [String: Any],
               let text = outputTr["text"] as? String, !text.isEmpty {
                emit(outputTranscript: text)
            }
            return
        }

        // Error event — Gemini uses a standard googleapis "error" envelope.
        if let errorObj = json["error"] as? [String: Any] {
            let msg = (errorObj["message"] as? String) ?? "Unknown Gemini error"
            record("Gemini API error: \(msg)")
            emit(state: .error(msg))
            emit(error: .apiError(msg))
            return
        }

        #if DEBUG
        record("Unhandled Gemini event keys: \(Array(json.keys))")
        #endif
    }

    // MARK: - Emit helpers

    private func emit(state: APIConnectionState) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didChangeConnectionState: state)
        }
    }
    private func emit(error: AppError) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didEncounterError: error)
        }
    }
    private func emit(didConnect: Void) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidConnect(self)
        }
    }
    private func emit(disconnect error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidDisconnect(self, error: error)
        }
    }
    private func emit(outputTranscript text: String) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveOutputTranscript: text, phase: .delta, sessionID: eventSessionID)
        }
    }
    private func emit(inputTranscript text: String) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveInputTranscript: text, phase: .delta, sessionID: eventSessionID)
        }
    }
    private func emit(outputAudio data: Data) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveOutputAudio: data)
        }
    }
    private func publishHealth(quality: ConnectionQuality, event: String, force: Bool = false) {
        let health = RealtimeConnectionHealth(
            quality: quality,
            latencyMs: nil,
            queuedAudioChunks: audioQueue.count,
            droppedAudioChunks: droppedAudioChunks,
            reconnectAttempts: reconnectAttempts,
            lastEventDescription: event,
            sentAudioChunks: sentAudioChunks,
            receivedOutputAudioChunks: receivedOutputAudioChunks,
            receivedTranscriptDeltas: receivedTranscriptDeltas
        )
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didUpdateHealth: health)
        }
    }

    private func record(_ message: String) {
        #if DEBUG
        print("[Gemini] \(ISO8601DateFormatter().string(from: Date())) \(message)")
        #endif
    }
}

extension GeminiRealtimeService: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        serialQueue.async { [weak self] in
            guard let self = self, webSocketTask === self.webSocketTask else { return }
            self.diagnosticSubject.send("Gemini WebSocket upgrade succeeded → sending setup")
            self.sendSetupOnQueue()
            self.receiveMessageOnQueue()
        }
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        // Decode the server's close reason. RFC 6455 mandates a UTF-8
        // string in the close frame's payload — Gemini puts the error
        // message here when it rejects our setup. This is the single most
        // useful diagnostic for "connect → immediate close" failures.
        let reasonString: String = {
            guard let reason = reason, !reason.isEmpty else { return "(no reason payload)" }
            return String(data: reason, encoding: .utf8) ?? "(non-UTF8: \(reason.count) bytes)"
        }()
        let codeName = Self.closeCodeName(closeCode)

        serialQueue.async { [weak self] in
            guard let self = self else { return }
            guard webSocketTask === self.webSocketTask else { return }

            self.diagnosticSubject.send("Gemini WebSocket closed: code=\(closeCode.rawValue) (\(codeName)), reason=\"\(reasonString)\"")

            switch self.phase {
            case .connected, .connecting:
                self.teardownAndScheduleReconnect()
            case .idle, .disconnected:
                break
            }
        }
    }

    private static func closeCodeName(_ code: URLSessionWebSocketTask.CloseCode) -> String {
        switch code {
        case .invalid:            return "invalid"
        case .normalClosure:      return "normalClosure"
        case .goingAway:          return "goingAway"
        case .protocolError:      return "protocolError"
        case .unsupportedData:    return "unsupportedData"
        case .noStatusReceived:   return "noStatusReceived"
        case .abnormalClosure:    return "abnormalClosure"
        case .invalidFramePayloadData: return "invalidFramePayloadData"
        case .policyViolation:    return "policyViolation"
        case .messageTooBig:      return "messageTooBig"
        case .mandatoryExtensionMissing: return "mandatoryExtensionMissing"
        case .internalServerError: return "internalServerError"
        case .tlsHandshakeFailure: return "tlsHandshakeFailure"
        @unknown default:         return "unknown(\(code.rawValue))"
        }
    }
}

// MARK: - IFlytekRealtimeService
//
// iFLYTEK speech-translation pipeline against the GLOBAL endpoints
// (global.xfyun.cn). Because the China-exclusive Interactive Speech
// Translation (IST) WebSocket product isn't offered globally, we build
// the pipeline ourselves from two services that ARE on the global site:
//
//   1. Short Form ASR (IAT) — `wss://iat-api-sg.xf-yun.com/v2/iat`
//      WebSocket. We stream 16 kHz PCM16 audio in; iFLYTEK streams text
//      back. Each utterance ends with a `ls: true` flag (last sentence).
//
//   2. Machine Translation (xftrans) — `https://its-api-sg.xf-yun.com/v2/its`
//      HTTPS POST. We send the finalized source-language text per
//      utterance; iFLYTEK returns the translated text. Stateless.
//
// Auth — both endpoints share the same three credentials (AppID, APIKey,
// APISecret) and the same HMAC-SHA256 primitive over slightly different
// signature origins:
//   * IAT: signed URL (auth in query params, no body)
//   * xftrans: signed Authorization header (auth covers `digest` of body)
//
// TTS — the spoken output is rendered by iOS's built-in
// AVSpeechSynthesizer (via `SpeechOutputService`). iFLYTEK's "voice"
// picker selects iOS TTS quality tiers, not server voices.
//
// Docs:
//   IAT v2: https://global.xfyun.cn/doc/asr/voicedictation/API.html
//   xftrans: https://global.xfyun.cn/doc/nlp/xftrans/API.html
import CryptoKit

final class IFlytekRealtimeService: NSObject, RealtimeTranslationProvider {

    let providerID: RealtimeProviderID = .iflytek

    weak var delegate: RealtimeTranslationDelegate?
    private(set) var targetLanguageCode: String
    private(set) var sessionIdentity = UUID()
    /// Currently configured source language (ISO-639 short code like
    /// "en", "de", "zh"). Updatable via `updateSourceLanguage(_:)`;
    /// triggers a reconnect if the value changes while connected so the
    /// new language reaches IAT in the next opening frame.
    ///
    /// Special value "auto" means: the user wants auto-detection. IAT
    /// itself can't auto-detect, so we run NLLanguageRecognizer over
    /// recognized transcripts and store the result in
    /// `runtimeDetectedSourceCode`. If detection differs from the
    /// language IAT is currently configured with for several
    /// utterances in a row, we soft-reconnect with the new family.
    private var sourceLanguageCode: String = "auto"

    /// Result of on-device language detection over the last few
    /// recognized utterances — only meaningful when `sourceLanguageCode
    /// == "auto"`. Used to feed `iflytekSourceLanguageCode()` so the
    /// xftrans `from` field is correct even though IAT can't tell us.
    private var runtimeDetectedSourceCode: String?

    /// Stats for the language-detection switching heuristic: count of
    /// consecutive utterances where NLLanguageRecognizer suggested a
    /// language DIFFERENT from the one IAT is currently configured for.
    /// At a threshold (3 in a row), we trigger a soft reconnect.
    private var detectionMismatchCount: Int = 0

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?

    private var appID: String?
    private var apiKey: String?
    private var apiSecret: String?

    private var reconnectAttempts = 0
    private var phase: Phase = .idle
    private var sessionGeneration = 0
    private var pendingTimeoutWorkItem: DispatchWorkItem?
    private var pendingReconnectWorkItem: DispatchWorkItem?
    private var audioQueue: [BufferedAudioChunk] = []
    private var nextAudioSequence = 0
    private var droppedAudioChunks = 0
    private var sentAudioChunks = 0
    private var receivedTranscriptDeltas = 0
    private var isDrainingAudioQueue = false
    private var chinaNetworkModeEnabled = true

    /// First-frame flag — IAT distinguishes status 0 (with business
    /// config) from status 1 (just audio). Stays true for the lifetime
    /// of one WebSocket session.
    private var firstFrameSent = false

    /// Accumulator for IAT word segments within the current utterance.
    /// Keyed by IAT's `sn` (sentence number); the assembled transcript
    /// is the values of this dict joined in `sn` order.
    ///
    /// With `dwa: "wpgs"` enabled, IAT streams partial results and may
    /// retract earlier ones:
    ///   `pgs: "apd"` ⇒ append the current `sn` to the accumulator
    ///   `pgs: "rpl", rg: [start, end]` ⇒ replace all keys in the
    ///       inclusive range [start, end] with this new chunk
    /// Cleared when `ls: true` arrives.
    private var partialSegments: [Int: String] = [:]

    /// Dedup guard for translated output. xftrans is idempotent but the
    /// view model layers (transcript store + TTS) don't tolerate the same
    /// text appearing twice in a row.
    private var lastDeliveredNormalized: String = ""

    /// Timestamp of the last time we received audio from the capture
    /// pipeline. Used during silentDisconnect (session rotation) to
    /// decide whether the user is actively speaking — if audio flowed
    /// in the last few seconds, we keep the IAT session warm even
    /// when the queue is momentarily empty, so the UI doesn't flash
    /// "Idle" between every utterance.
    private var lastAudioReceivedAt: Date?

    private let serialQueue = DispatchQueue(label: "com.speechkey.iflytek")
    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.speechkey.iflytek.delegate"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let converter = AudioFormatConverter.shared
    /// Dedicated HTTP session for xftrans POSTs. Separate from the
    /// WebSocket URLSession so cancelling the IAT socket doesn't kill
    /// in-flight translations.
    private let httpSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    /// Free-form diagnostic events surfaced into the global diagnostics
    /// store so the user's debug report can show iFLYTEK-specific signals
    /// (signed-URL date, response codes, close reasons).
    let diagnosticSubject = PassthroughSubject<String, Never>()

    // MARK: - RTASR backend (Phase 2)
    //
    // When `IFlytekBackendSettings.useRTASR` is on AND the connect
    // attempt succeeds, the STT layer routes through RTASR's
    // continuous-streaming endpoint instead of IAT's single-utterance
    // socket. The MT layer (xftrans + Hybrid gpt-4o-mini) is
    // unchanged — `requestTranslation(_:)` is called the same way
    // for both backends.
    //
    // `rtasrService` is created on the main actor, but our serialQueue
    // is a background queue, so all access bounces through `Task {
    // @MainActor }`. Yes, that's ugly. The alternative was to make
    // the whole iFLYTEK service @MainActor which is a bigger refactor.
    private var rtasrService: IFlytekRTASRService?

    /// Phase 2 — UUID for the IST segment we're currently translating.
    /// Set in the IST delegate's `didReceiveTranscript(isFinal:true)`
    /// branch and consumed by the chained EN→DE call so the German
    /// translation can be emitted with the same correlation ID as the
    /// source Chinese segment, allowing the `MeetingTranscriptStore`
    /// to line them up across the three columns.
    private var currentMeetingSegmentID: UUID?
    /// Phase 9D — parallel handle into `LatencyTracer`. Opened at the
    /// IST final-transcript hop so each translated segment has a
    /// stable trace ID across `capture / serverRecv / mtStart /
    /// mtEnd / uiUpdate`. Cleared with `currentMeetingSegmentID`
    /// after parallel MT dispatch so the next segment opens a fresh
    /// one. `nil` when meeting/hybrid path is not active.
    private var currentMeetingTraceID: UUID?

    /// Helper: stamp a stage on the current meeting trace from the
    /// serial-queue context. Hops to the LatencyTracer's MainActor.
    /// First-write-wins per stage keeps retries idempotent.
    nonisolated private func mainStampTrace(_ id: UUID?, _ stage: LatencyTracer.Stage) {
        guard let id else { return }
        Task { @MainActor in
            LatencyTracer.shared.stamp(id, stage)
        }
    }
    /// Cached snapshot of `IFlytekBackendSettings.useRTASR` taken at
    /// connect time. Read on the serial queue to decide the dispatch
    /// path. Kept in sync via `IFlytekBackendSettings.useRTASR` on
    /// next reconnect — flipping the toggle mid-session takes effect
    /// on the next reconnect, not the current socket.
    private var usingRTASR: Bool = false
    /// Buffered failure flag so once RTASR rejects an account
    /// (code 11200), this session falls back to IAT and we don't
    /// keep retrying RTASR until the user explicitly switches.
    private var rtasrFallbackEngaged: Bool = false

    private enum Phase: Equatable {
        case idle
        case connecting(generation: Int)
        case connected
        case disconnected
    }

    init(targetLanguageCode: String) {
        self.targetLanguageCode = targetLanguageCode
        super.init()
    }

    // MARK: - Provider protocol

    /// Stub for the single-key protocol method. iFLYTEK needs three
    /// credentials — the real entry point is
    /// `configureCredentials(appID:apiKey:apiSecret:)`. The view model
    /// calls THAT one. This single-key version is kept only because
    /// `RealtimeTranslationProvider` requires it; it just stashes the
    /// value as the apiKey component.
    func configure(apiKey: String) {
        serialQueue.async { [weak self] in
            self?.apiKey = apiKey
        }
    }

    /// Primary configuration entry point. All three credentials must be
    /// supplied for a successful connect; missing any of them surfaces an
    /// `apiKeyMissing` error.
    func configureCredentials(appID: String, apiKey: String, apiSecret: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.appID = appID
            self.apiKey = apiKey
            self.apiSecret = apiSecret
        }
    }

    func updateTargetLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.targetLanguageCode != code
            self.targetLanguageCode = code
            if didChange, case .connected = self.phase {
                self.audioQueue.removeAll(keepingCapacity: true)
                self.record("Target language changed → reconnect")
                self.teardownAndScheduleReconnect()
            }
        }
    }

    func updateSourceLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.sourceLanguageCode != code
            self.sourceLanguageCode = code
            if didChange, case .connected = self.phase {
                // IAT's source-language setting is baked into the
                // opening frame — there's no way to switch mid-session.
                // Reconnect so the next opening frame announces the new
                // language. Clear the audio queue too — anything we've
                // buffered was for the OLD language.
                self.audioQueue.removeAll(keepingCapacity: true)
                self.record("Source language changed to \(code) → reconnect")
                self.teardownAndScheduleReconnect()
            }
        }
    }

    func setVoice(_ voice: String) {
        // iFLYTEK IST emits text only — TTS quality tier is applied by
        // SpeechOutputService on the view-model side. No-op here.
        _ = voice
    }

    func setChinaNetworkModeEnabled(_ isEnabled: Bool) {
        serialQueue.async { [weak self] in
            self?.chinaNetworkModeEnabled = isEnabled
        }
    }

    func connect() {
        serialQueue.async { [weak self] in
            self?.beginConnectOnQueue(isReconnect: false)
        }
    }

    func disconnect() {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            // Tear down whichever backend is live.
            if self.usingRTASR {
                Task { @MainActor [weak self] in
                    self?.rtasrService?.disconnect()
                    self?.rtasrService = nil
                }
            } else {
                self.sendFinalFrameOnQueue()
            }
            self.cancelAllWorkItems()
            self.tearDownSocketOnQueue()
            self.phase = .idle
            self.emit(state: .idle)
            self.emit(disconnect: nil)
            self.publishHealth(quality: .offline, event: "Disconnected", force: true)
        }
    }

    func sendAudioData(_ data: Data) {
        // Resample from capture pipeline's 24 kHz to iFLYTEK's
        // required 16 kHz. Same sample-rate for both IAT and RTASR
        // so the converter call is identical regardless of backend.
        guard let resampled = converter.resamplePCM16Mono(
            data,
            from: Constants.Audio.sampleRate,
            to: Constants.API.iflytekInputSampleRate
        ) else { return }

        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.lastAudioReceivedAt = Date()

            // RTASR branch — forward straight to the RTASR service
            // which manages its own connect/queue/send. IAT-style
            // audio-chunk queueing is bypassed entirely.
            if self.usingRTASR {
                if case .disconnected = self.phase {
                    self.beginConnectOnQueue(isReconnect: false)
                }
                let chunk = resampled
                Task { @MainActor [weak self] in
                    self?.rtasrService?.sendAudio(chunk)
                }
                return
            }

            // IAT path (legacy).
            self.enqueueAudioDataOnQueue(resampled)
            // Lazy reconnect: if a previous IAT session was closed by
            // the server after silence timeout (we transitioned to
            // .disconnected without retrying), this audio burst is what
            // re-opens it. The audio is already in the queue and will
            // drain once the new session is .connected and `firstFrame`
            // has been sent.
            if case .disconnected = self.phase {
                self.beginConnectOnQueue(isReconnect: false)
            }
            self.drainAudioQueueOnQueue()
        }
    }

    func refreshSession(reason: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.record("Refreshing iFLYTEK session: \(reason)")
            self.audioQueue.removeAll(keepingCapacity: true)
            self.teardownAndScheduleReconnect()
        }
    }

    // MARK: - Connect lifecycle

    private func beginConnectOnQueue(isReconnect: Bool) {
        guard let appID = appID, let apiKey = apiKey, let apiSecret = apiSecret,
              !appID.isEmpty, !apiKey.isEmpty, !apiSecret.isEmpty else {
            emit(state: .invalidAPIKey)
            emit(error: .apiKeyMissing)
            return
        }
        if case .connecting = phase { return }
        if case .connected = phase {
            emit(state: .connected)
            return
        }

        cancelAllWorkItems()
        tearDownSocketOnQueue()
        if !isReconnect {
            reconnectAttempts = 0
            // Fresh user-initiated connect → reset the per-session
            // IST fallback flag so IST gets another chance on every
            // recording start. Without this, one transient TLS
            // hiccup permanently silences RTASR until the app
            // process restarts. Also tear down any zombie IST
            // service from a previous session — those keep
            // reconnecting in the background, burning the keep-
            // alive budget on a dead path.
            if rtasrFallbackEngaged {
                diagnosticSubject.send("Fresh connect — clearing rtasrFallbackEngaged so IST gets a new attempt")
                rtasrFallbackEngaged = false
            }
            if let zombie = rtasrService {
                Task { @MainActor in
                    zombie.disconnect()
                }
                rtasrService = nil
            }
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration
        sessionIdentity = UUID()
        phase = .connecting(generation: generation)
        firstFrameSent = false
        lastDeliveredNormalized = ""
        partialSegments.removeAll(keepingCapacity: true)

        if reconnectAttempts == 0 {
            emit(state: .connecting)
        } else {
            emit(state: .reconnecting(attempt: reconnectAttempts))
        }

        // Phase 2 — backend dispatch. Resolve once per connect; the
        // chosen backend stays sticky for this socket's lifetime.
        // `rtasrFallbackEngaged` is the per-session veto: if RTASR
        // returned an account-not-enabled error earlier in this
        // session we don't retry RTASR until the user reconnects
        // manually.
        let useRTASRSetting = IFlytekBackendSettings.useRTASR
        let rawUseRTASR  = UserDefaults.standard.bool(forKey: "iflytek.backend.useRTASR_v1")
        let rawMigrated  = UserDefaults.standard.bool(forKey: "iflytek.backend.useRTASR_v1.migrated")
        diagnosticSubject.send("RTASR check: setting=\(useRTASRSetting) raw(use=\(rawUseRTASR), migrated=\(rawMigrated)) fallbackEngaged=\(rtasrFallbackEngaged)")
        let wantsRTASR: Bool = {
            if rtasrFallbackEngaged { return false }
            return useRTASRSetting
        }()
        if wantsRTASR {
            usingRTASR = true
            diagnosticSubject.send("iFLYTEK backend = RTASR (continuous streaming)")
            connectRTASROnQueue(appID: appID, apiKey: apiKey, apiSecret: apiSecret)
            return
        }
        usingRTASR = false
        diagnosticSubject.send("iFLYTEK backend = IAT (single-utterance)")
        publishHealth(quality: reconnectAttempts == 0 ? .degraded : .reconnecting,
                      event: "Connecting iFLYTEK", force: true)

        guard let url = buildSignedURL(apiKey: apiKey, apiSecret: apiSecret) else {
            phase = .disconnected
            emit(state: .serverUnreachable)
            return
        }
        diagnosticSubject.send(
            "iFLYTEK IAT URL host=\(url.host ?? "?") path=\(url.path) " +
            "appIDLen=\(appID.count) apiKeyLen=\(apiKey.count) apiSecretLen=\(apiSecret.count) " +
            "queryLen=\(url.query?.count ?? 0)"
        )

        record("Opening iFLYTEK websocket (generation \(generation))")
        var request = URLRequest(url: url)
        request.timeoutInterval = Constants.API.connectionTimeoutSeconds

        let session = URLSession(configuration: .default, delegate: self, delegateQueue: delegateQueue)
        urlSession = session
        webSocketTask = session.webSocketTask(with: request)
        webSocketTask?.resume()

        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.serialQueue.async {
                guard case .connecting(let g) = self.phase, g == generation else { return }
                self.record("iFLYTEK connect timeout")
                self.teardownAndScheduleReconnect()
            }
        }
        pendingTimeoutWorkItem = timeoutItem
        serialQueue.asyncAfter(deadline: .now() + Constants.API.connectionTimeoutSeconds, execute: timeoutItem)
    }

    /// Build the iFLYTEK IAT signed-URL handshake. Signature must be
    /// fresh — server rejects requests where `date` is more than ~5 min
    /// off its clock, so we re-sign on every connect attempt.
    ///
    /// IAT and xftrans share the same signing primitive but use it on
    /// different surfaces: IAT puts it in URL query params (this
    /// function), xftrans puts it in the Authorization header along
    /// with a Digest of the request body (see `buildXftransAuthHeader`).
    private func buildSignedURL(apiKey: String, apiSecret: String) -> URL? {
        let host = Constants.API.iflytekIATHost
        let path = Constants.API.iflytekIATPath
        let date = iflytekRFC1123Date(Date())

        // Signature origin must be EXACTLY this triple, with \n between
        // each line and no trailing newline. Off-by-one = HMAC rejected.
        let signatureOrigin = "host: \(host)\ndate: \(date)\nGET \(path) HTTP/1.1"
        guard let signatureBase64 = hmacSHA256Base64(signatureOrigin, secret: apiSecret) else {
            return nil
        }

        let authorizationOrigin = "api_key=\"\(apiKey)\", algorithm=\"hmac-sha256\", headers=\"host date request-line\", signature=\"\(signatureBase64)\""
        guard let authorizationData = authorizationOrigin.data(using: .utf8) else { return nil }
        let authorizationBase64 = authorizationData.base64EncodedString()

        var components = URLComponents()
        components.scheme = "wss"
        components.host = host
        components.path = path
        components.queryItems = [
            URLQueryItem(name: "authorization", value: authorizationBase64),
            URLQueryItem(name: "date", value: date),
            URLQueryItem(name: "host", value: host)
        ]
        return components.url
    }

    // MARK: - Shared signing helpers

    /// RFC1123 GMT date in iFLYTEK's required format. Locale must be
    /// POSIX so weekday/month names are English regardless of the user's
    /// region settings — otherwise German users would get "Mi., 20 Nov..."
    /// and the server would reject.
    private func iflytekRFC1123Date(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }

    /// HMAC-SHA256(message, secret) → base64. Returns nil only on UTF-8
    /// conversion failure (won't happen for ASCII inputs).
    private func hmacSHA256Base64(_ message: String, secret: String) -> String? {
        guard let secretData = secret.data(using: .utf8),
              let messageData = message.data(using: .utf8) else { return nil }
        let key = SymmetricKey(data: secretData)
        let mac = HMAC<SHA256>.authenticationCode(for: messageData, using: key)
        return Data(mac).base64EncodedString()
    }

    /// SHA-256(data) → base64, prefixed with "SHA-256=". This is the
    /// `Digest` header value xftrans expects.
    private func sha256DigestHeader(_ body: Data) -> String {
        let hash = SHA256.hash(data: body)
        return "SHA-256=" + Data(hash).base64EncodedString()
    }

    private func tearDownSocketOnQueue() {
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        firstFrameSent = false
    }

    private func cancelAllWorkItems() {
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
    }

    private func teardownAndScheduleReconnect() {
        cancelAllWorkItems()
        tearDownSocketOnQueue()
        phase = .disconnected
        emit(disconnect: nil)

        reconnectAttempts += 1
        let attemptForUser = min(reconnectAttempts, Constants.API.reconnectVisibleAttemptCount)
        emit(state: .reconnecting(attempt: attemptForUser))
        publishHealth(quality: .reconnecting, event: "Reconnecting iFLYTEK", force: true)

        let exp = pow(2.0, Double(reconnectAttempts - 1)) * Constants.API.reconnectMinDelaySeconds
        let cap = Constants.API.reconnectMaxDelaySeconds
        let jitter = Double.random(in: 0...(chinaNetworkModeEnabled
                                            ? Constants.API.reconnectJitterSecondsChina
                                            : Constants.API.reconnectJitterSecondsStandard))
        let delay = min(cap, exp) + jitter

        let item = DispatchWorkItem { [weak self] in
            self?.serialQueue.async { self?.beginConnectOnQueue(isReconnect: true) }
        }
        pendingReconnectWorkItem = item
        serialQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Tear down the IAT socket and transition to `.disconnected`
    /// WITHOUT scheduling a reconnect. Used when the server ends our
    /// per-utterance IAT session (silence timeout, ls=true final
    /// segment, or 10165 invalid-handle session rotation).
    ///
    /// Smart behavior: if audio is already queued when we end one
    /// session, we know the user is still speaking — so immediately
    /// re-open the connection WITHOUT emitting an `.idle` state in
    /// between. That keeps the UI badge steady on "Connected" through
    /// the rotation instead of flickering `.connected → .idle →
    /// .connecting → .connected` every 7-8 seconds. The user just
    /// sees a brief audio gap, which is the irreducible cost of IAT's
    /// per-utterance design.
    private func silentDisconnectOnQueue(reason: String) {
        cancelAllWorkItems()
        tearDownSocketOnQueue()
        phase = .disconnected
        firstFrameSent = false

        // CRITICAL: if the IAT session ended while the user was mid-
        // sentence (partial text accumulated but no `ls: true` arrived
        // yet), flush that partial through xftrans before dropping it.
        // Otherwise the few words right before each session rotation
        // would be lost from the user's perspective. We accept that
        // partial mid-sentence translations may be imperfect — better
        // a slightly-off translation than dropped words.
        let pending = assembledPartialText()
        partialSegments.removeAll(keepingCapacity: true)
        if !pending.isEmpty {
            diagnosticSubject.send("iFLYTEK rotation: flushing \(pending.count) chars of partial text before close")
            translateSegmentOnQueue(pending)
        }

        publishHealth(quality: .offline,
                      event: "iFLYTEK session ended: \(reason)",
                      force: true)

        // Decide whether to keep the IAT pipeline "warm" or let it go
        // idle. Two signals say "user is actively recording, keep
        // warm":
        //   (a) the audio queue has chunks waiting to send, OR
        //   (b) audio flowed within the last ~2 seconds (the queue
        //       drained super fast and is empty *right now*, but the
        //       capture pipeline is clearly still producing data).
        //
        // Without (b), every IAT session rotation would flicker the UI
        // through `.idle` even mid-sentence — because the drain pace is
        // faster than the rotation gap, so the queue is usually empty
        // at the exact moment of disconnect.
        let recentAudio: Bool = {
            guard let last = lastAudioReceivedAt else { return false }
            return Date().timeIntervalSince(last) < 2.0
        }()

        if !audioQueue.isEmpty || recentAudio {
            diagnosticSubject.send("iFLYTEK rotating session (recording active) — staying warm")
            beginConnectOnQueue(isReconnect: false)
        } else {
            // Genuinely quiet — let the UI show idle. Lazy-reconnect
            // when audio arrives again via `sendAudioData`.
            emit(state: .idle)
            emit(disconnect: nil)
        }
    }

    // MARK: - Outbound framing

    /// Sends the opening status=0 frame to IAT: `common` (AppID) +
    /// `business` (IAT recognition config, NOT translation) + empty
    /// `data`. Translation happens in a separate xftrans HTTP call once
    /// IAT delivers a finalized utterance.
    ///
    /// Notable business fields:
    ///   language: ASR-style code with locale (en_us / zh_cn / de_de / …)
    ///   domain:   "iat" = general short-form recognition
    ///   accent:   "mandarin" required for zh_cn; ignored otherwise
    ///   vad_eos:  end-of-speech silence threshold (ms). 1.5 s gives
    ///             reasonably snappy segment boundaries without splitting
    ///             mid-thought when users pause briefly.
    private func sendOpeningFrameOnQueue() {
        guard let appID = appID, webSocketTask != nil else { return }

        let iatLanguage = iatRecognitionLanguageCode(for: iflytekSourceLanguageCode())

        // `dwa: "wpgs"` enables IAT's incremental/partial-result mode.
        // Without wpgs, IAT only sends a result when an utterance ends
        // (silence > vad_eos). With wpgs, IAT streams partial guesses
        // as the user speaks AND signals corrections via `pgs` = "apd"
        // (append a new sentence chunk) or "rpl" (replace a range of
        // earlier sentences with this corrected text). The result is a
        // recognizably "live" feel — the English source text appears
        // word-by-word as the user speaks, instead of in a single
        // delayed burst after they pause.
        //
        // Translation (xftrans) is still only triggered on `ls: true`
        // (utterance final), so we don't waste xftrans quota
        // re-translating every intermediate guess.
        // Domain hotwords (Aufgabe 4B). IMPORTANT: iFLYTEK IAT does
        // NOT accept inline hotwords in the `business` block —
        // server returns `code=10163 param validate error
        // '$.business.personal_word' unknown field` for any inline
        // attempt. Real hotword support on IAT requires a separate
        // resource-upload flow (POST a list to the iFLYTEK Open
        // Platform → get a resource ID → reference that ID in the
        // session). That's a multi-API-call integration we haven't
        // built yet.
        //
        // For now: we KEEP the `IFlytekHotwordCatalog` enum and the
        // Settings toggles so the user's intent persists across
        // versions, but we DON'T inject the invalid field. The
        // diagnostic line acknowledges this so we don't silently
        // claim hotwords are active when they aren't.
        let activeDomains = IFlytekHotwordCatalog.currentActiveDomains()
        let business: [String: Any] = [
            "language": iatLanguage,
            "domain":   "iat",
            "accent":   "mandarin",
            "vad_eos":  Constants.API.iflytekVADEndSilenceMs,
            "dwa":      "wpgs"
        ]
        if !activeDomains.isEmpty {
            diagnosticSubject.send("iFLYTEK Hotwords: \(activeDomains.count) domain(s) configured but inline injection is unsupported by IAT — pending resource-upload integration.")
        }
        let common: [String: Any] = ["app_id": appID]
        let data: [String: Any] = [
            "status":   0,
            "audio":    "",
            "format":   Constants.API.iflytekAudioFormat,
            "encoding": Constants.API.iflytekAudioEncoding
        ]
        let payload: [String: Any] = [
            "common":   common,
            "business": business,
            "data":     data
        ]
        diagnosticSubject.send("iFLYTEK IAT opening frame: language=\(iatLanguage) vad_eos=\(Constants.API.iflytekVADEndSilenceMs)ms")
        sendJSONOnQueue(payload)
        firstFrameSent = true

        // IAT does NOT acknowledge the opening frame — there's no
        // "ready" event we can wait for. The server stays silent until
        // we send audio AND it recognizes something. So treat the
        // session as live right here. If the server closes us shortly
        // after (silence timeout, ~10 s), the receive/close handlers
        // route to silentDisconnectOnQueue, and the next audio burst
        // will lazily re-open.
        if case .connecting = phase {
            pendingTimeoutWorkItem?.cancel()
            pendingTimeoutWorkItem = nil
            phase = .connected
            reconnectAttempts = 0
            record("iFLYTEK IAT session ready (post-opening-frame)")
            publishHealth(quality: .good, event: "iFLYTEK connected", force: true)
            emit(state: .connected)
            emit(didConnect: ())
            drainAudioQueueOnQueue()
        }
    }

    /// Empty status=2 frame — tells IAT we're done sending audio for
    /// this session. Sent before disconnect.
    private func sendFinalFrameOnQueue() {
        guard webSocketTask != nil, firstFrameSent else { return }
        let payload: [String: Any] = [
            "data": [
                "status":   2,
                "audio":    "",
                "format":   Constants.API.iflytekAudioFormat,
                "encoding": Constants.API.iflytekAudioEncoding
            ]
        ]
        sendJSONOnQueue(payload)
    }

    private func sendJSONOnQueue(_ payload: [String: Any]) {
        guard let task = webSocketTask,
              let json = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: json, encoding: .utf8) else { return }
        task.send(.string(str)) { [weak self] error in
            guard let error = error, let self = self else { return }
            self.serialQueue.async {
                self.record("iFLYTEK send error: \(error.localizedDescription)")
                self.teardownAndScheduleReconnect()
            }
        }
    }

    // MARK: - Audio queue

    private func enqueueAudioDataOnQueue(_ data: Data) {
        // iFLYTEK works better with frames around 1280 bytes; if a single
        // incoming blob is much larger, we still send it as one frame
        // (the server accepts up to ~32 KB per frame). Splitting here
        // would help bandwidth on flaky networks but adds complexity —
        // current implementation prefers simplicity.
        let chunk = BufferedAudioChunk(sequence: nextAudioSequence, createdAt: Date(), data: data)
        nextAudioSequence += 1
        audioQueue.append(chunk)
        while audioQueue.count > Constants.API.maxBufferedAudioChunks {
            audioQueue.removeFirst()
            droppedAudioChunks += 1
        }
    }

    private func drainAudioQueueOnQueue() {
        guard case .connected = phase, firstFrameSent, !isDrainingAudioQueue,
              let task = webSocketTask else { return }
        guard !audioQueue.isEmpty else { return }

        isDrainingAudioQueue = true
        let chunk = audioQueue.removeFirst()

        let payload: [String: Any] = [
            "data": [
                "status":   1,
                "audio":    chunk.data.base64EncodedString(),
                "format":   Constants.API.iflytekAudioFormat,
                "encoding": Constants.API.iflytekAudioEncoding
            ]
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: json, encoding: .utf8) else {
            isDrainingAudioQueue = false
            drainAudioQueueOnQueue()
            return
        }
        task.send(.string(str)) { [weak self] error in
            guard let self = self else { return }
            self.serialQueue.async {
                self.isDrainingAudioQueue = false
                if let error = error {
                    self.audioQueue.insert(chunk, at: 0)
                    self.record("iFLYTEK audio send failed: \(error.localizedDescription)")
                    self.teardownAndScheduleReconnect()
                } else {
                    self.sentAudioChunks += 1
                    if self.sentAudioChunks == 1 || self.sentAudioChunks % 20 == 0 {
                        self.publishHealth(quality: .good, event: "iFLYTEK sent audio \(self.sentAudioChunks)")
                    }
                    self.drainAudioQueueOnQueue()
                }
            }
        }
    }

    // MARK: - Inbound

    private func receiveMessageOnQueue() {
        guard let task = webSocketTask else { return }
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.serialQueue.async {
                switch result {
                case .success(let message):
                    self.handleMessage(message)
                    self.receiveMessageOnQueue()
                case .failure(let error):
                    let nsError = error as NSError
                    self.record("iFLYTEK receive failed: domain=\(nsError.domain) code=\(nsError.code) desc=\(nsError.localizedDescription)")
                    self.diagnosticSubject.send("iFLYTEK receive failure: code=\(nsError.code) — \(nsError.localizedDescription)")

                    // IAT closes the session via TCP RST (POSIX 57)
                    // rather than a clean WebSocket close frame after
                    // its silence timeout. So this `.failure` branch
                    // is the primary place where we observe "session
                    // is over". If we were `.connected`, that's the
                    // expected per-utterance teardown — silent
                    // disconnect. If we were still `.connecting`, the
                    // attempt itself failed — real retry with backoff.
                    switch self.phase {
                    case .connected:
                        self.silentDisconnectOnQueue(reason: "receive failure code=\(nsError.code)")
                    case .connecting:
                        self.teardownAndScheduleReconnect()
                    case .idle, .disconnected:
                        break
                    }
                }
            }
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message) {
        let raw: String
        switch message {
        case .string(let s):     raw = s
        case .data(let d):       raw = String(data: d, encoding: .utf8) ?? ""
        @unknown default:        return
        }
        guard let messageData = raw.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any] else {
            return
        }

        // Note: the `.connecting` → `.connected` transition is done
        // synchronously in `sendOpeningFrameOnQueue` — IAT never sends
        // an explicit ack, so we can't gate the transition on the first
        // message. By the time we reach `handleMessage`, we're already
        // `.connected`.

        // IAT error envelope. Some codes are recoverable (session
        // lifecycle errors that lazy-reconnect fixes transparently)
        // and shouldn't bother the user; others are real failures.
        if let code = parsed["code"] as? Int, code != 0 {
            let serverMessage = (parsed["message"] as? String) ?? "iFLYTEK IAT error code \(code)"
            record("iFLYTEK IAT error: code=\(code) msg=\(serverMessage)")
            diagnosticSubject.send("iFLYTEK IAT error code=\(code): \(serverMessage)")

            // 10165 "invalid handle" = IAT's per-utterance session
            // lifetime has elapsed (~7-8 sec of continuous audio).
            // The very next thing that happens is the server closes
            // the socket; `receiveMessageOnQueue` will see the close,
            // route us through `silentDisconnectOnQueue`, and the
            // next audio burst lazy-reconnects with a fresh session.
            // No user-visible failure — don't paint the UI red for
            // a normal session rotation.
            let recoverableIATCodes: Set<Int> = [10165]
            if recoverableIATCodes.contains(code) {
                return
            }

            emit(state: .error(serverMessage))
            emit(error: .apiError(serverMessage))
            return
        }

        // IAT result envelope:
        //   { code:0, data: { result: { sn, ls, bg, ed, ws: [{cw:[{w}]}] }, status }, sid }
        // We accumulate `ws[].cw[].w` into the current segment; when
        // `result.ls == true` arrives, the utterance is finalized and
        // we hand the segment to xftrans for translation.
        guard let data = parsed["data"] as? [String: Any] else { return }
        let iatStatus = (data["status"] as? Int) ?? 0

        if let result = data["result"] as? [String: Any] {
            // 1) Reconstruct the visible text from this frame's
            //    `ws[].cw[].w` word array.
            var segmentText = ""
            if let ws = result["ws"] as? [[String: Any]] {
                for w in ws {
                    if let cw = w["cw"] as? [[String: Any]] {
                        for c in cw {
                            if let word = c["w"] as? String {
                                segmentText += word
                            }
                        }
                    }
                }
            }

            // 2) Apply the wpgs (word-partial-grain-stream) operation.
            //    `sn` = sentence number this frame belongs to.
            //    `pgs` = "apd" (append/update) | "rpl" (replace range).
            //    `rg`  = [start, end] inclusive replacement range (for rpl).
            let sn = (result["sn"] as? Int) ?? 0
            let pgs = (result["pgs"] as? String) ?? "apd"

            if pgs == "rpl", let rg = result["rg"] as? [Int], rg.count == 2 {
                let start = rg[0]
                let end = rg[1]
                // Drop any earlier guesses in the replaced range, then
                // store this frame's text under the new `sn`.
                for k in start...end {
                    partialSegments.removeValue(forKey: k)
                }
                if !segmentText.isEmpty {
                    partialSegments[sn] = segmentText
                }
            } else {
                // "apd" (default): set/append the sentence at `sn`.
                if !segmentText.isEmpty {
                    partialSegments[sn] = segmentText
                }
            }

            // 3) Stream the assembled source text to the UI. While IAT is
            // still refining, this is a full partial hypothesis and must
            // replace the visible partial. When `ls` arrives, it becomes a
            // final segment and must commit exactly once.
            let assembled = assembledPartialText()
            let isLastSentence = (result["ls"] as? Bool) ?? false
            if !assembled.isEmpty {
                emit(inputTranscript: assembled, phase: isLastSentence ? .final : .partial)
            }

            // 4) `ls: true` ⇒ utterance is final. Take the assembled
            //    text, translate via xftrans, reset accumulator.
            if isLastSentence, !assembled.isEmpty {
                // On-device language detection — only needed when the
                // user has the source picker on "auto". If detection
                // disagrees with what IAT is currently configured for,
                // we count toward a soft-reconnect threshold.
                if sourceLanguageCode == "auto" {
                    handleLanguageDetectionOnQueue(text: assembled)
                }
                partialSegments.removeAll(keepingCapacity: true)
                translateSegmentOnQueue(assembled)
            }
        }

        // IAT status == 2 means the server has finished this WS session
        // (silence-EOS triggered). Reset dedup so the next utterance
        // can re-emit identical text if needed.
        if iatStatus == 2 {
            lastDeliveredNormalized = ""
        }
    }

    /// Joins all partial-segment values in `sn` order. Called whenever
    /// IAT updates the partial state, to compose the running transcript.
    private func assembledPartialText() -> String {
        let sortedKeys = partialSegments.keys.sorted()
        return sortedKeys
            .compactMap { partialSegments[$0] }
            .joined()
    }

    /// Hands a finalized source-language utterance to xftrans HTTP
    /// translation. On success, the translated text flows out via
    /// `didReceiveOutputTranscript` and the view model's TTS pipeline
    /// picks it up. Falls back to emitting the source text on translation
    /// failure so the user at least sees what they said (better than
    /// silence).
    private func translateSegmentOnQueue(_ text: String) {
        let target = iflytekTargetLanguageCode(for: targetLanguageCode)
        let source = iflytekSourceLanguageCode()   // Reflects the user's source-language pick

        // Shortcut: if the user picked English as target, translation is
        // a no-op. Emit the recognized text directly to save an API call.
        if source == target {
            deliverTranslated(text)
            return
        }

        // Hybrid pipeline branch (Aufgabe 4B+, ZH→EN optimal).
        // When `iflytek.hybrid.useOpenAIMT_v1` is on AND a valid
        // OpenAI key is in the Keychain, replace the xftrans MT
        // call with `gpt-4o-mini` chat-completion. STT (IAT) stays
        // the same — best-in-class Mandarin recognition — but the
        // translation layer upgrades to OpenAI's stronger English
        // output, especially for technical/business vocabulary.
        // The xftrans path remains the default and the fallback.
        // Phase 5E — Hybrid MT activates when the toggle is on
        // AND we have credentials for *either* OpenAI or DeepSeek
        // (Settings picks which provider to use). Without any MT
        // key configured we fall through to xftrans.
        let hasOpenAIKey  = KeychainHelper.shared.getAPIKey(for: .openAI) != nil
        let hasDeepSeekKey = KeychainHelper.shared.getAPIKey(for: .deepSeek) != nil
        let useOpenAIMT = HybridModeSettings.useOpenAIMT
            && (hasOpenAIKey || hasDeepSeekKey)
        if useOpenAIMT {
            // Diagnostic label reflects which MT provider is
            // actually being used — flipping the DeepSeek toggle
            // in Settings should be visible in the log.
            let mtLabel = HybridModeSettings.useDeepSeekForMT ? "DeepSeek" : "OpenAI gpt-4o-mini"
            diagnosticSubject.send("Hybrid MT: routing through \(mtLabel)")
            // Snapshot the segment UUID. With Phase 5B's parallel
            // DE call we no longer need to hold it across the EN
            // completion — both calls are kicked off back-to-back
            // here and run independently.
            let segmentID = currentMeetingSegmentID
            // Phase 9D — stamp the moment we actually fire MT
            // requests. The gap between `serverRecv` and
            // `mtStart` should be tiny (<5 ms in nominal). If
            // the diagnostic log shows a multi-hundred-ms gap
            // here, the serial queue is back-pressured by an
            // unrelated workload.
            let traceID = self.currentMeetingTraceID
            mainStampTrace(traceID, .mtStart)
            // Phase 5B — fire the DE call in PARALLEL with the EN
            // call instead of chaining EN→DE. Two HTTP requests
            // race; whichever finishes first emits to its column.
            // For a typical segment this cuts the perceived ZH→DE
            // latency from EN_latency+DE_latency (~2 s) to
            // max(EN, DE) (~1 s).
            if HybridModeSettings.translateToGermanEnabled,
               let segmentID = segmentID,
               !text.isEmpty {
                performDirectGermanTranslation(chineseText: text, segmentID: segmentID)
            }
            // Release the segment UUID immediately — the parallel
            // DE call already captured its own copy.
            self.currentMeetingSegmentID = nil
            performOpenAIHybridTranslation(text, from: source, to: target) { [weak self] result in
                guard let self = self else { return }
                self.serialQueue.async {
                    switch result {
                    case .success(let translated):
                        // Phase 9D — Hybrid MT (EN leg) completed.
                        // We use the EN completion as the dominant
                        // mt-stage stamp because EN is the primary
                        // column the user reads in Bosch/UAES China
                        // meetings; the DE call runs in parallel.
                        self.mainStampTrace(traceID, .mtEnd)
                        self.deliverTranslated(translated)
                    case .failure(let err):
                        self.record("Hybrid MT failed: \(err.localizedDescription)")
                        self.diagnosticSubject.send("Hybrid MT error: \(err.localizedDescription) — falling back to xftrans")
                        // Fall back to xftrans so the user still
                        // gets a translation rather than nothing.
                        self.performXftransTranslation(text, from: source, to: target) { fallback in
                            self.serialQueue.async {
                                switch fallback {
                                case .success(let translated):
                                    self.deliverTranslated(translated)
                                case .failure(let err2):
                                    self.emit(error: .apiError("Translation unavailable: \(err2.localizedDescription)"))
                                }
                            }
                        }
                    }
                }
            }
            return
        }

        // xftrans has a 240-char usable limit. For longer segments,
        // split on sentence boundaries (period/?/!) when possible, else
        // hard-chunk by length. Each chunk becomes one POST.
        let chunks = splitForXftrans(text, maxChars: Constants.API.iflytekTransMaxTextChars)
        for chunk in chunks {
            performXftransTranslation(chunk, from: source, to: target) { [weak self] result in
                guard let self = self else { return }
                self.serialQueue.async {
                    switch result {
                    case .success(let translated):
                        self.deliverTranslated(translated)
                    case .failure(let err):
                        self.record("iFLYTEK xftrans failed: \(err.localizedDescription)")
                        self.diagnosticSubject.send("xftrans error: \(err.localizedDescription)")
                        // IMPORTANT: do NOT change `apiConnectionState`
                        // here. The IAT (recognition) socket is still
                        // happily delivering audio — only the *translation
                        // stage* of our pipeline is failing. Flipping the
                        // overall state to .error would make the UI show
                        // a big "CONNECTION ERROR" badge and stop the
                        // user from being able to keep speaking.
                        //
                        // Just surface the error so the view model can
                        // display a "Translation service unavailable"
                        // banner without tearing the recognition session
                        // down.
                        self.emit(error: .apiError("Translation unavailable: \(err.localizedDescription)"))
                    }
                }
            }
        }
    }

    /// Deduped delivery to the delegate. Matches the dedup pattern used
    /// for OpenAI/Gemini elsewhere in the app — strip whitespace and
    /// punctuation, lowercase compare against last delivered.
    private func deliverTranslated(_ text: String) {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return }
        if normalized == lastDeliveredNormalized { return }
        lastDeliveredNormalized = normalized
        receivedTranscriptDeltas += 1
        publishHealth(quality: .good, event: "iFLYTEK translated text")
        emit(outputTranscript: text, phase: .final)
        // Phase 9D — UI committed. Stamp `uiUpdate`, which
        // triggers LatencyTracer to format and emit the
        // summary log line, then clear the trace handle so
        // the next segment opens a fresh one.
        let traceID = self.currentMeetingTraceID
        self.currentMeetingTraceID = nil
        mainStampTrace(traceID, .uiUpdate)
    }

    /// Split a long string into xftrans-friendly chunks. Prefers sentence
    /// boundaries; falls back to whitespace; falls back to hard cut.
    private func splitForXftrans(_ text: String, maxChars: Int) -> [String] {
        if text.count <= maxChars { return [text] }

        var chunks: [String] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            if remaining.count <= maxChars {
                chunks.append(String(remaining))
                break
            }
            // Look for a sentence-ending boundary within the first maxChars.
            let head = remaining.prefix(maxChars)
            let punctuation: Set<Character> = [".", "?", "!", "。", "?", "!"]
            if let cutIdx = head.lastIndex(where: { punctuation.contains($0) }) {
                let cutPoint = remaining.index(after: cutIdx)
                chunks.append(String(remaining[..<cutPoint]).trimmingCharacters(in: .whitespacesAndNewlines))
                remaining = remaining[cutPoint...]
                continue
            }
            // Fall back to whitespace.
            if let spaceIdx = head.lastIndex(where: { $0.isWhitespace }) {
                chunks.append(String(remaining[..<spaceIdx]).trimmingCharacters(in: .whitespacesAndNewlines))
                remaining = remaining[remaining.index(after: spaceIdx)...]
                continue
            }
            // Hard cut as last resort.
            let cutPoint = remaining.index(remaining.startIndex, offsetBy: maxChars)
            chunks.append(String(remaining[..<cutPoint]))
            remaining = remaining[cutPoint...]
        }
        return chunks.filter { !$0.isEmpty }
    }

    /// Strips whitespace and trailing punctuation for de-dup comparison.
    private func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.trimmingCharacters(in: .punctuationCharacters)
        return stripped.lowercased()
    }

    // MARK: - Language mapping
    //
    // Two different language-code conventions are needed:
    //
    //   IAT (ASR) uses locale-style codes:
    //     en_us, en_uk, zh_cn, ja_jp, ko_kr, fr_fr, es_es, de_de, ru_ru
    //
    //   xftrans (MT) uses 2-3 letter compact codes:
    //     cn, en, ja, ko, fr, es, de, ru, ar, vi, th, hi, yue
    //
    // We assume source = English (the app's primary input language).
    // If you later add user-selectable source, thread it through both
    // mappers below.

    private func iflytekSourceLanguageCode() -> String {
        // 2-letter code for xftrans `from`. Locale-styled in
        // `iatRecognitionLanguageCode`. Driven by `sourceLanguageCode`,
        // which the view model updates from the user's source-language
        // picker. iFLYTEK's source-language family uses "cn" for
        // Chinese; everywhere else the two-letter ISO code matches.
        //
        // For "auto", we resolve to whatever the on-device language
        // detector observed last (`runtimeDetectedSourceCode`). If
        // nothing's been detected yet, fall back to English — IAT
        // CANNOT accept "auto" as a value (the server rejects it), so
        // we always have to send a concrete language family in the
        // opening frame. The detector then drives soft-reconnects with
        // the actual language as utterances flow in.
        let effective = (sourceLanguageCode == "auto")
            ? (runtimeDetectedSourceCode ?? "en")
            : sourceLanguageCode
        switch effective {
        case "zh", "zh-CN", "zh-cn": return "cn"
        default:                     return effective
        }
    }

    /// IAT's `business.language` value. Locale-styled.
    private func iatRecognitionLanguageCode(for sourceCode: String) -> String {
        switch sourceCode {
        case "en": return "en_us"
        case "zh", "cn": return "zh_cn"
        case "ja": return "ja_jp"
        case "ko": return "ko_kr"
        case "fr": return "fr_fr"
        case "es": return "es_es"
        case "de": return "de_de"
        case "ru": return "ru_ru"
        default:   return "en_us"
        }
    }

    /// xftrans `business.to` value for the user's selected app-side target.
    private func iflytekTargetLanguageCode(for appCode: String) -> String {
        switch appCode {
        case "zh", "zh-CN", "zh-cn": return "cn"
        case "ja", "jp":             return "ja"
        case "ko":                   return "ko"
        case "fr":                   return "fr"
        case "es":                   return "es"
        case "ru":                   return "ru"
        case "de":                   return "de"
        case "it":                   return "it"     // not officially listed; server may reject
        case "en":                   return "en"
        default:                     return appCode  // pass through; server will reject if invalid
        }
    }

    // MARK: - xftrans HTTP translation
    //
    // POST https://its-api-sg.xf-yun.com/v2/its
    //
    // Headers:
    //   Content-Type: application/json
    //   Accept: application/json,version=1.0
    //   Host: its-api-sg.xf-yun.com
    //   Date: <RFC1123 GMT>
    //   Digest: SHA-256=<base64(sha256(body))>
    //   Authorization: api_key="...", algorithm="hmac-sha256",
    //                  headers="host date request-line digest",
    //                  signature="<base64(hmac256(signatureOrigin, secret))>"
    //
    // Body:
    //   { "common": {"app_id": "<APPID>"},
    //     "business": {"from": "en", "to": "de"},
    //     "data": {"text": "<base64(utf8(text))>"} }

    private enum XftransError: Error, LocalizedError {
        case missingCredentials
        case requestSerialization
        case http(Int, String)
        case decoding
        case serverError(Int, String)

        var errorDescription: String? {
            switch self {
            case .missingCredentials:   return "iFLYTEK credentials missing"
            case .requestSerialization: return "Failed to build xftrans request"
            case .http(let code, _):    return "xftrans HTTP \(code)"
            case .decoding:             return "xftrans response could not be decoded"
            case .serverError(let code, let msg): return "xftrans error \(code): \(msg)"
            }
        }
    }

    private func performXftransTranslation(_ text: String,
                                           from: String,
                                           to: String,
                                           completion: @escaping (Result<String, Error>) -> Void) {
        guard let appID = appID, let apiKey = apiKey, let apiSecret = apiSecret else {
            completion(.failure(XftransError.missingCredentials))
            return
        }
        guard let textData = text.data(using: .utf8) else {
            completion(.failure(XftransError.requestSerialization))
            return
        }
        let textBase64 = textData.base64EncodedString()

        let body: [String: Any] = [
            "common":   ["app_id": appID],
            "business": ["from": from, "to": to],
            "data":     ["text": textBase64]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            completion(.failure(XftransError.requestSerialization))
            return
        }

        let host = Constants.API.iflytekTransHost
        let path = Constants.API.iflytekTransPath
        let date = iflytekRFC1123Date(Date())
        let digest = sha256DigestHeader(bodyData)

        // Signature origin order matches `headers="host date request-line digest"`.
        let signatureOrigin = "host: \(host)\ndate: \(date)\nPOST \(path) HTTP/1.1\ndigest: \(digest)"
        guard let signatureBase64 = hmacSHA256Base64(signatureOrigin, secret: apiSecret) else {
            completion(.failure(XftransError.requestSerialization))
            return
        }
        let authorization = "api_key=\"\(apiKey)\", algorithm=\"hmac-sha256\", headers=\"host date request-line digest\", signature=\"\(signatureBase64)\""

        guard let url = URL(string: "https://\(host)\(path)") else {
            completion(.failure(XftransError.requestSerialization))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json,version=1.0", forHTTPHeaderField: "Accept")
        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(date, forHTTPHeaderField: "Date")
        request.setValue(digest, forHTTPHeaderField: "Digest")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.httpBody = bodyData

        let session = httpSession
        // Capture for diagnostic logging — closures can't mutate captured
        // self.diagnosticSubject directly from the dataTask completion
        // because we're outside the serialQueue; route through a hop.
        let diag = self.diagnosticSubject
        let serialQueue = self.serialQueue

        let task = session.dataTask(with: request) { data, response, error in
            if let error = error {
                serialQueue.async {
                    diag.send("xftrans network error: \(error.localizedDescription)")
                }
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, let data = data else {
                serialQueue.async { diag.send("xftrans: no HTTP response") }
                completion(.failure(XftransError.decoding))
                return
            }
            // Log the response body on any non-200 — this is what tells
            // us "service not activated" vs "auth failed" vs "bad body".
            // Truncate to keep logs sane.
            if http.statusCode != 200 {
                let snippet = String(data: data, encoding: .utf8) ?? "(non-utf8 body)"
                let trimmed = String(snippet.prefix(400))
                serialQueue.async {
                    diag.send("xftrans HTTP \(http.statusCode) body=\(trimmed)")
                }
                completion(.failure(XftransError.http(http.statusCode, trimmed)))
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                serialQueue.async {
                    let snippet = String(data: data, encoding: .utf8) ?? "(non-utf8 body)"
                    diag.send("xftrans: non-JSON 200 body=\(String(snippet.prefix(200)))")
                }
                completion(.failure(XftransError.decoding))
                return
            }
            if let code = json["code"] as? Int, code != 0 {
                let msg = (json["message"] as? String) ?? "unknown"
                serialQueue.async {
                    diag.send("xftrans server error code=\(code) message=\(msg)")
                }
                completion(.failure(XftransError.serverError(code, msg)))
                return
            }
            // Path: data.result.trans_result.dst
            guard let dataObj = json["data"] as? [String: Any],
                  let result = dataObj["result"] as? [String: Any],
                  let transResult = result["trans_result"] as? [String: Any],
                  let dst = transResult["dst"] as? String else {
                serialQueue.async {
                    let snippet = String(data: data, encoding: .utf8) ?? ""
                    diag.send("xftrans: success but couldn't find dst in body=\(String(snippet.prefix(300)))")
                }
                completion(.failure(XftransError.decoding))
                return
            }
            completion(.success(dst))
        }
        task.resume()
    }

    // MARK: - Hybrid MT (Aufgabe 4B+) — OpenAI gpt-4o-mini
    //
    // Drop-in MT replacement for the xftrans HTTP call when the
    // user enables Hybrid Mode in Settings. Same input/output
    // contract as `performXftransTranslation` so the call-site
    // dispatch in `requestTranslation` only has to branch once.
    //
    // Why gpt-4o-mini specifically:
    //   * ~$0.15 / 1M input tokens → fractions of a cent per
    //     meeting minute.
    //   * Sub-500ms p50 on /chat/completions for short prompts
    //     (most translation chunks are <50 tokens).
    //   * Strong technical English output — handles automotive,
    //     power electronics, and business jargon without the
    //     "translation-ese" awkwardness common in xftrans for
    //     complex sentences.
    //
    // MARK: - Phase 5E — DeepSeek / OpenAI MT endpoint resolution

    /// Resolved MT endpoint config — used by BOTH the primary
    /// ZH→EN call (`performOpenAIHybridTranslation`) and the
    /// parallel ZH→DE call (`performDirectGermanTranslation`).
    /// Keeps the routing logic in one place so flipping the
    /// DeepSeek toggle in Settings affects every MT leg
    /// consistently.
    private struct MTEndpointConfig {
        let url: URL
        let apiKey: String
        let model: String
        let providerLabel: String      // For diagnostic logs
    }

    /// Resolve the MT endpoint based on the user's Settings:
    ///   * `useDeepSeekForMT` ON AND DeepSeek key present
    ///     → api.deepseek.com / deepseek-chat
    ///   * otherwise (default, fallback)
    ///     → api.openai.com / gpt-4o-mini
    ///
    /// Returns `nil` when neither provider has usable
    /// credentials — caller should report missing-credentials
    /// rather than firing a request that's guaranteed to 401.
    private func resolveMTEndpoint() -> MTEndpointConfig? {
        // Preferred path: DeepSeek when the toggle is on and the
        // key is configured. DeepSeek's chat completions API is
        // a drop-in for OpenAI's — same request body, same
        // response shape — so the rest of the function doesn't
        // need to branch.
        if HybridModeSettings.useDeepSeekForMT,
           let deepSeekKey = KeychainHelper.shared.getAPIKey(for: .deepSeek),
           !deepSeekKey.isEmpty,
           let url = URL(string: "https://api.deepseek.com/chat/completions") {
            return MTEndpointConfig(
                url: url,
                apiKey: deepSeekKey,
                model: "deepseek-chat",
                providerLabel: "DeepSeek"
            )
        }
        // Fallback (and default): OpenAI gpt-4o-mini.
        if let openAIKey = KeychainHelper.shared.getAPIKey(for: .openAI),
           !openAIKey.isEmpty,
           let url = URL(string: "https://api.openai.com/v1/chat/completions") {
            return MTEndpointConfig(
                url: url,
                apiKey: openAIKey,
                model: Constants.API.openAITranscribeChatModel,
                providerLabel: "OpenAI"
            )
        }
        return nil
    }

    // The system prompt is borrowed from the same hardened prompt
    // we use elsewhere for the realtime endpoint (see
    // `Constants.Prompts.translationSystem(...)`) — it locks the
    // model into strict translation mode and prevents the
    // "helpful assistant" drift.
    private func performOpenAIHybridTranslation(_ text: String,
                                                from: String,
                                                to: String,
                                                completion: @escaping (Result<String, Error>) -> Void) {
        // Phase 5E — endpoint is now Settings-driven. DeepSeek
        // when configured + toggled on, OpenAI otherwise. The
        // local names `openAIKey`/`url` stay for consistency
        // with the rest of the function; they hold whichever
        // provider's credentials we resolved.
        guard let endpoint = resolveMTEndpoint() else {
            completion(.failure(XftransError.missingCredentials))
            return
        }
        let url = endpoint.url
        let apiKey = endpoint.apiKey

        // Resolve `to` (xftrans code) into the user-readable target
        // language name expected by the system prompt template.
        let targetReadable: String = {
            switch to {
            case "en":  return "English"
            case "de":  return "German"
            case "cn", "zh": return "Chinese"
            case "ja":  return "Japanese"
            case "ko":  return "Korean"
            case "fr":  return "French"
            case "es":  return "Spanish"
            case "ru":  return "Russian"
            case "it":  return "Italian"
            default:    return to
            }
        }()

        // Phase 4 — glossary injection, gated by the Phase 5A
        // master toggle. Default OFF for realtime feel; the user
        // opts in per meeting when terminology consistency
        // matters more than 200-500 ms of TTFT.
        //
        // `from` is iFLYTEK's xftrans code; map "cn" → "zh" so
        // the glossary store reads the right column.
        let glossarySource = (from == "cn" ? "zh" : from)
        let vocabBlock = HybridModeSettings.glossaryEnabled
            ? GlossaryStore.shared.promptBlock(source: glossarySource, target: to)
            : ""

        let systemPrompt = """
        You are a professional interpreter. Translate the user's text into \(targetReadable).
        Output ONLY the translation. No preamble, no explanation, no language tags.
        Preserve technical terminology verbatim (e.g. IGBT, MOSFET, BMS, ECU, ADAS, SiC, GaN).
        Match the speaker's register; keep tone natural for business or technical conversation.\(vocabBlock)
        """

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15
        // `model` is endpoint-resolved (gpt-4o-mini for OpenAI,
        // deepseek-chat for DeepSeek). DeepSeek's chat
        // completions API doesn't recognize OpenAI's `user`
        // safety identifier, so we only attach it when we know
        // we're talking to OpenAI.
        var body: [String: Any] = [
            "model": endpoint.model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user",   "content": text]
            ],
            "temperature": 0.2,                // low — translation, not creative writing
            "max_tokens": 500                   // covers ~300 words; xftrans cap was 240 chars
        ]
        if endpoint.providerLabel == "OpenAI" {
            body["user"] = Constants.API.safetyIdentifier
        }
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            completion(.failure(error))
            return
        }

        let session = self.httpSession
        let diag = self.diagnosticSubject
        let serialQueue = self.serialQueue
        let task = session.dataTask(with: request) { data, response, error in
            if let error = error {
                serialQueue.async { diag.send("Hybrid MT network error: \(error.localizedDescription)") }
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, let data = data else {
                completion(.failure(XftransError.decoding))
                return
            }
            guard http.statusCode == 200 else {
                let snippet = String(data: data, encoding: .utf8) ?? "(non-utf8)"
                let trimmed = String(snippet.prefix(400))
                serialQueue.async { diag.send("Hybrid MT HTTP \(http.statusCode): \(trimmed)") }
                completion(.failure(XftransError.http(http.statusCode, trimmed)))
                return
            }
            do {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let first = choices.first,
                      let message = first["message"] as? [String: Any],
                      let content = message["content"] as? String else {
                    completion(.failure(XftransError.decoding))
                    return
                }
                let translated = content.trimmingCharacters(in: .whitespacesAndNewlines)
                // Phase 4 — alias corrections; gated by Phase 5A
                // master toggle so the regex pass is skipped
                // entirely when the user wants peak speed.
                let corrected = HybridModeSettings.glossaryEnabled
                    ? GlossaryStore.shared.applyCanonicalCorrections(translated, language: to)
                    : translated
                completion(.success(corrected))
            } catch {
                completion(.failure(error))
            }
        }
        task.resume()
    }

    // MARK: - Phase 2 — chained EN→DE for German column

    /// Phase 5B — direct ZH→DE translation, fired in PARALLEL with
    /// the primary ZH→EN call instead of being chained off the
    /// English result. Cuts ~1 second from the perceived DE
    /// latency because we don't wait for the English call to
    /// finish before starting German.
    ///
    /// Quality tradeoff: previously the EN translation acted as
    /// a "correction layer" — sometimes gpt-4o-mini's EN output
    /// disambiguated a Chinese phrase that the same model would
    /// have rendered differently going direct to German. In
    /// practice on our test traffic the direct-from-Chinese
    /// approach produces equivalent (sometimes better) German
    /// because the model has the raw source rather than a
    /// possibly-lossy English bridge.
    private func performDirectGermanTranslation(chineseText: String,
                                                segmentID: UUID) {
        // Phase 5E — same DeepSeek/OpenAI routing as the EN call.
        guard let endpoint = resolveMTEndpoint() else {
            return
        }
        let url = endpoint.url
        let apiKey = endpoint.apiKey

        // Phase 5A — gated glossary; both source and target
        // languages now ZH→DE.
        let vocabBlockDE = HybridModeSettings.glossaryEnabled
            ? GlossaryStore.shared.promptBlock(source: "zh", target: "de")
            : ""

        let systemPrompt = """
        You are a professional interpreter for Chinese↔German business meetings (automotive, power electronics, technical).
        Translate the user's Chinese text into German.
        Output ONLY the German translation, no preamble, no quotes, no language tags.
        Preserve technical terminology VERBATIM (e.g. IGBT, MOSFET, BMS, ECU, TCU, ADAS, OBD, SiC, GaN, OEM, KPI, OKR).
        Match the speaker's register — natural business German, not literal word-by-word.
        Do not repeat or restate. One translation per input.\(vocabBlockDE)
        """

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15
        var body: [String: Any] = [
            "model": endpoint.model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user",   "content": chineseText]
            ],
            "temperature": 0.2,
            "max_tokens": 500
        ]
        if endpoint.providerLabel == "OpenAI" {
            body["user"] = Constants.API.safetyIdentifier
        }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            return
        }
        request.httpBody = bodyData

        diagnosticSubject.send("Direct ZH→DE via \(endpoint.providerLabel) (segUUID=\(segmentID.uuidString.prefix(8)))")

        let svc: any RealtimeTranslationProvider = self
        httpSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                Task { @MainActor in
                    self.diagnosticSubject.send("Direct DE network error: \(error.localizedDescription)")
                }
                return
            }
            guard let http = response as? HTTPURLResponse, let data = data, http.statusCode == 200 else {
                let snippet = data.flatMap { String(data: $0, encoding: .utf8) } ?? "(no body)"
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                Task { @MainActor in
                    self.diagnosticSubject.send("Direct DE HTTP \(code): \(snippet.prefix(200))")
                }
                return
            }
            do {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let first = choices.first,
                      let message = first["message"] as? [String: Any],
                      let content = message["content"] as? String else {
                    return
                }
                let germanRaw = content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !germanRaw.isEmpty else { return }
                let german = HybridModeSettings.glossaryEnabled
                    ? GlossaryStore.shared.applyCanonicalCorrections(germanRaw, language: "de")
                    : germanRaw
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.diagnosticSubject.send("Direct DE done: \"\(german.prefix(60))\(german.count > 60 ? "…" : "")\"")
                    self.delegate?.realtimeService(
                        svc,
                        didReceiveSecondaryTranslation: german,
                        language: "de",
                        phase: .final,
                        segmentID: segmentID
                    )
                }
            } catch {
                Task { @MainActor in
                    self.diagnosticSubject.send("Direct DE parse error: \(error.localizedDescription)")
                }
            }
        }.resume()
    }

    // MARK: - Emit helpers

    private func emit(state: APIConnectionState) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didChangeConnectionState: state)
        }
    }
    private func emit(error: AppError) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didEncounterError: error)
        }
    }
    private func emit(didConnect: Void) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidConnect(self)
        }
    }
    private func emit(disconnect error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidDisconnect(self, error: error)
        }
    }
    private func emit(outputTranscript text: String, phase: TranscriptEventPhase = .delta) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveOutputTranscript: text, phase: phase, sessionID: eventSessionID)
        }
    }
    private func emit(inputTranscript text: String, phase: TranscriptEventPhase = .delta) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveInputTranscript: text, phase: phase, sessionID: eventSessionID)
        }
    }

    private func emit(detectedSourceLanguage code: String) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didDetectSourceLanguage: code)
        }
    }

    /// Run on-device language detection over a finalized utterance and
    /// decide whether IAT needs a soft reconnect onto a different
    /// language family. Called only when `sourceLanguageCode == "auto"`.
    private func handleLanguageDetectionOnQueue(text: String) {
        guard let detected = LanguageDetector.detect(text) else {
            // Confidence too low — don't bias the detection state.
            return
        }
        runtimeDetectedSourceCode = detected
        emit(detectedSourceLanguage: detected)
        diagnosticSubject.send("iFLYTEK NL-detect: '\(text.prefix(40))' → \(detected)")

        // Compare to the family IAT is currently configured for.
        let iatFamily = iatRecognitionLanguageCode(for: detected)
        let currentFamily = iatRecognitionLanguageCode(for: iflytekSourceLanguageCode())
        if iatFamily != currentFamily {
            detectionMismatchCount += 1
            if detectionMismatchCount >= 3 {
                diagnosticSubject.send("iFLYTEK auto-switch: \(currentFamily) → \(iatFamily) (3 consecutive detections)")
                detectionMismatchCount = 0
                // Soft reconnect — closes the IAT socket; lazy reconnect
                // re-opens it with the new language family read out of
                // `iflytekSourceLanguageCode()` (which now resolves to
                // the new `runtimeDetectedSourceCode`).
                audioQueue.removeAll(keepingCapacity: true)
                teardownAndScheduleReconnect()
            }
        } else {
            detectionMismatchCount = 0
        }
    }

    private func publishHealth(quality: ConnectionQuality, event: String, force: Bool = false) {
        let health = RealtimeConnectionHealth(
            quality: quality,
            latencyMs: nil,
            queuedAudioChunks: audioQueue.count,
            droppedAudioChunks: droppedAudioChunks,
            reconnectAttempts: reconnectAttempts,
            lastEventDescription: event,
            sentAudioChunks: sentAudioChunks,
            receivedOutputAudioChunks: 0,   // IST doesn't emit audio chunks
            receivedTranscriptDeltas: receivedTranscriptDeltas
        )
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didUpdateHealth: health)
        }
    }

    private func record(_ message: String) {
        #if DEBUG
        print("[iFLYTEK] \(ISO8601DateFormatter().string(from: Date())) \(message)")
        #endif
    }

    // MARK: - RTASR backend connect (Phase 2)
    //
    // Builds + starts an `IFlytekRTASRService`, wires its
    // diagnostic subject into ours, and bridges its
    // `IFlytekRTASRServiceDelegate` callbacks back into the
    // existing `requestTranslation(_:)` / `emit(state:)` /
    // `emit(error:)` machinery so the rest of the codebase doesn't
    // know which backend ran.
    private func connectRTASROnQueue(appID: String, apiKey: String, apiSecret: String) {
        // Pipe RTASR's own diagnostics through ours so the user's
        // export shows a single timeline. Held weakly so the cancel
        // path doesn't leak the subscription.
        let diag = diagnosticSubject
        Task { @MainActor [weak self] in
            guard let self else { return }
            let svc = IFlytekRTASRService(appID: appID, apiKey: apiKey, apiSecret: apiSecret)
            svc.delegate = self
            // Forward inner diagnostics.
            let cancellable = svc.diagnosticSubject.sink { message in
                diag.send(message)
            }
            // Retain via a hold on the service itself — when we
            // disconnect (`self.rtasrService = nil`), the cancellable
            // is released along with the service.
            objc_setAssociatedObject(
                svc,
                "rtasrDiagSubscription",
                cancellable,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            self.rtasrService = svc
            svc.connect()
        }
    }
}

// MARK: - RTASR delegate bridging (Phase 2)

extension IFlytekRealtimeService: IFlytekISTServiceDelegate {

    nonisolated func istServiceDidStart(_ service: IFlytekISTService) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.phase = .connected
            self.reconnectAttempts = 0
            self.emit(state: .connected)
            self.emit(didConnect: ())
            self.publishHealth(quality: .good, event: "RTASR connected", force: true)
        }
    }

    nonisolated func istService(_ service: IFlytekISTService,
                                  didReceiveTranscript text: String,
                                  isFinal: Bool) {
        // Route through the existing source-transcript + MT path so
        // the rest of the pipeline (Hybrid OpenAI MT, language
        // detection, transcript UI rendering) keeps working unchanged.
        serialQueue.async { [weak self] in
            guard let self else { return }
            // We KNOW the source language is Chinese — the IST
            // service is configured with `language=zh_cn` at first-
            // frame time. Stamp the runtime detection so
            // `iflytekSourceLanguageCode()` returns "cn" instead of
            // defaulting to "en", which would falsely match the
            // target and short-circuit translation
            // (deliverTranslated(text) without calling MT). Without
            // this line the user sees Chinese text echoed in the
            // "translation" column.
            if self.runtimeDetectedSourceCode != "zh" {
                self.runtimeDetectedSourceCode = "zh"
                // Also surface the detection to the view model so the
                // header subtitle flips from "Auto-detect" to
                // "Chinese detected → English" + so the language-lock
                // hysteresis starts.
                let svc: any RealtimeTranslationProvider = self
                let delegate = self.delegate
                Task { @MainActor in
                    delegate?.realtimeService(svc, didDetectSourceLanguage: "zh")
                }
            }
            // Surface the recognized source text as an input
            // transcript so the UI can show "what was heard".
            // The delegate is @MainActor-isolated, so we hop there
            // explicitly — Swift 6 strict concurrency rejects the
            // direct call from the serialQueue context.
            let phaseValue: TranscriptEventPhase = isFinal ? .final : .delta
            let sessionID = self.sessionIdentity
            let svc: any RealtimeTranslationProvider = self
            let delegate = self.delegate
            Task { @MainActor in
                delegate?.realtimeService(
                    svc,
                    didReceiveInputTranscript: text,
                    phase: phaseValue,
                    sessionID: sessionID
                )
            }
            // Only kick the MT layer on final segments — partials
            // would re-translate the same growing prefix on every
            // RTASR delta and burn through OpenAI quota.
            guard isFinal else { return }
            // Allocate a correlation UUID for the meeting store BEFORE
            // kicking off translation. The Hybrid MT success path
            // will reuse this to fire the chained EN→DE call with
            // the same ID. Cleared once both translations have been
            // emitted (or one fails).
            // Phase 9D — allocate a SINGLE UUID and reuse it
            // for both the meeting-store correlation and the
            // LatencyTracer trace. This eliminates the race
            // between "MainActor opens trace" and "serial queue
            // fires MT dispatch" — by the time the MT success
            // callback hops to LatencyTracer, the trace has
            // already been opened with this exact ID.
            let segmentID = UUID()
            self.currentMeetingSegmentID = segmentID
            self.currentMeetingTraceID = segmentID
            // Route tag distinguishes AirPods-HFP traces from
            // iPhone-mic traces in the emitted log lines.
            let routeTag = "ist"
            Task { @MainActor in
                LatencyTracer.shared.open(id: segmentID, route: routeTag)
                // IST already locked the phrase by the time we
                // landed here — stamp `.serverRecv` immediately
                // after `.capture` so the cap→srv delta in the
                // emitted trace reflects "time inside IST".
                LatencyTracer.shared.stamp(segmentID, .serverRecv)
            }
            self.translateSegmentOnQueue(text)
        }
    }

    nonisolated func istService(_ service: IFlytekISTService,
                                  didReceiveServerError code: String,
                                  desc: String) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            // Account-not-enabled / forbidden → engage IAT fallback
            // for the rest of this session. RTASR will be tried
            // again on next app launch (or sooner if the user flips
            // Settings → AI Providers → iFLYTEK back manually).
            let isFatal = ["11200", "10800", "10165"].contains(code)
            if isFatal {
                self.rtasrFallbackEngaged = true
                // 11200 specifically = "licc failed" = license check
                // failed. Surface a more actionable hint than the
                // generic "account not enabled" message — the most
                // common cause is an empty IP whitelist on the
                // console, not a missing license per se.
                let hint = code == "11200"
                    ? "IST license check failed (code 11200). Check iFLYTEK console → Real-time ASR → IP whitelist (must be empty or contain your current public IP), then verify the language pack is activated for this appid."
                    : "IST rejected the session (\(code) \(desc))"
                self.diagnosticSubject.send(hint)
                self.diagnosticSubject.send("Falling back to IAT for the rest of this session — flag stays sticky until the next user-initiated connect.")
                // Tear down the RTASR service and reconnect via IAT.
                Task { @MainActor [weak self] in
                    self?.rtasrService?.disconnect()
                    self?.rtasrService = nil
                }
                self.usingRTASR = false
                self.phase = .disconnected
                // `isReconnect: true` skips the freshness clauses in
                // beginConnectOnQueue — including the fallback-reset
                // we added for user-initiated connects. Otherwise we
                // immediately clear the just-set fallback flag and
                // re-try RTASR, looping forever.
                self.beginConnectOnQueue(isReconnect: true)
                return
            }
            self.diagnosticSubject.send("RTASR transient error \(code): \(desc)")
        }
    }

    nonisolated func istService(_ service: IFlytekISTService, didFail error: Error) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.diagnosticSubject.send("RTASR error: \(error.localizedDescription)")
            // RTASR service handles its own reconnect; we just log.
        }
    }

    nonisolated func istServiceDidExhaustReconnects(_ service: IFlytekISTService) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.diagnosticSubject.send("RTASR reconnect budget exhausted — falling back to IAT")
            self.rtasrFallbackEngaged = true
            Task { @MainActor [weak self] in
                self?.rtasrService?.disconnect()
                self?.rtasrService = nil
            }
            self.usingRTASR = false
            self.phase = .disconnected
            // See comment in didReceiveServerError — `isReconnect:
            // true` prevents the freshness-reset block from
            // clearing the fallback we just set.
            self.beginConnectOnQueue(isReconnect: true)
        }
    }
}

extension IFlytekRealtimeService: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        serialQueue.async { [weak self] in
            guard let self = self, webSocketTask === self.webSocketTask else { return }
            self.diagnosticSubject.send("iFLYTEK WebSocket upgrade succeeded → sending opening frame")
            self.sendOpeningFrameOnQueue()
            self.receiveMessageOnQueue()
        }
    }

    /// Surface URLSession-level connection failures (TCP timeout, DNS
    /// resolution, TLS handshake, HTTP upgrade rejection). Without
    /// this hook the URLSession error is silently dropped and the
    /// only visible signal is our own 12 s connection timeout firing —
    /// which masks WHY the connection failed. With this hook the
    /// diagnostic log carries the actual NSURLError code so we can
    /// distinguish "host unreachable" from "auth signature rejected"
    /// from "TLS distrust" etc.
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error = error else { return }
        let nsError = error as NSError
        let response = task.response as? HTTPURLResponse
        let httpInfo = response.map { "HTTP \($0.statusCode)" } ?? "no HTTP response"
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.diagnosticSubject.send(
                "iFLYTEK URLSession failed: domain=\(nsError.domain) " +
                "code=\(nsError.code) (\(self.urlErrorName(nsError.code))) " +
                "desc=\"\(nsError.localizedDescription)\" \(httpInfo)"
            )
            // Translate the most common HTTP errors to a user-facing
            // hint so the diagnostic export is self-explanatory and
            // the user doesn't have to come back to us for an
            // interpretation.
            if let statusCode = response?.statusCode {
                let hint: String?
                let isAuthFailure: Bool
                switch statusCode {
                case 401:
                    hint = "Likely causes: (1) credentials are from console.xfyun.cn (China-only) instead of console-global.xfyun.cn (Global); (2) the iFLYTEK app does not have IAT enabled; (3) device clock is more than ~5 min off from real time."
                    isAuthFailure = true
                case 403:
                    hint = "iFLYTEK denied access (HTTP 403). The app may have run out of trial quota, or the IAT service is not activated for this AppID."
                    isAuthFailure = true
                case 404:
                    hint = "iFLYTEK endpoint returned 404. The IAT host or path is no longer valid — check Constants.API.iflytekIATHost."
                    isAuthFailure = false
                case 429:
                    hint = "iFLYTEK rate-limited the request (HTTP 429). Wait a minute and retry, or check the app's QPS limits in the console."
                    isAuthFailure = false
                default:
                    hint = nil
                    isAuthFailure = false
                }
                if let hint = hint {
                    self.diagnosticSubject.send("iFLYTEK hint: \(hint)")
                }

                // Auth failures (401 / 403) are NOT recoverable by
                // retrying — the credentials are wrong / unauthorized.
                // Surface the hint to the UI as a proper
                // `apiKeyRejected` error, force the state into
                // `.invalidAPIKey`, and short-circuit any pending
                // reconnect schedule. Without this, didCloseWith's
                // `.connecting` branch would call
                // `teardownAndScheduleReconnect()` and the client
                // would burn through retries forever, with the user
                // seeing only a generic "Reconnecting…" state.
                if isAuthFailure {
                    self.cancelAllWorkItems()
                    self.tearDownSocketOnQueue()
                    self.phase = .disconnected
                    self.emit(state: .invalidAPIKey)
                    self.emit(error: .apiKeyRejected(
                        provider: "iFLYTEK Live",
                        serverDetail: hint
                    ))
                    self.publishHealth(
                        quality: .offline,
                        event: "Authentication rejected by iFLYTEK",
                        force: true
                    )
                }
            }
        }
    }

    /// Human-readable name for the most common NSURLError codes we
    /// see in the field. Helps the diagnostic export read clearly
    /// without forcing the reader to look up integer constants.
    private func urlErrorName(_ code: Int) -> String {
        switch code {
        case NSURLErrorTimedOut:              return "timed-out"
        case NSURLErrorCannotFindHost:        return "DNS-not-found"
        case NSURLErrorCannotConnectToHost:   return "host-unreachable"
        case NSURLErrorNetworkConnectionLost: return "connection-lost"
        case NSURLErrorNotConnectedToInternet: return "no-internet"
        case NSURLErrorSecureConnectionFailed: return "TLS-failed"
        case NSURLErrorServerCertificateUntrusted: return "server-cert-untrusted"
        case NSURLErrorBadServerResponse:     return "bad-server-response"
        case NSURLErrorUserCancelledAuthentication: return "auth-cancelled"
        case NSURLErrorUserAuthenticationRequired: return "auth-required"
        default:                              return "other"
        }
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        let reasonString: String = {
            guard let reason = reason, !reason.isEmpty else { return "(no reason payload)" }
            return String(data: reason, encoding: .utf8) ?? "(non-UTF8: \(reason.count) bytes)"
        }()
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            guard webSocketTask === self.webSocketTask else { return }

            self.diagnosticSubject.send("iFLYTEK WebSocket closed: code=\(closeCode.rawValue), reason=\"\(reasonString)\"")

            switch self.phase {
            case .connected:
                // IAT is per-utterance. Clean WS close after session ends
                // (silence timeout or final segment) → silent disconnect.
                // Next audio burst will lazily re-open.
                self.silentDisconnectOnQueue(reason: "WS close code=\(closeCode.rawValue)")
            case .connecting:
                // Connect attempt itself failed — real retry is warranted.
                self.teardownAndScheduleReconnect()
            case .idle, .disconnected:
                break
            }
        }
    }
}

// MARK: - GroqRealtimeService
//
// Groq-backed pipeline: on-device VAD chunks 16 kHz PCM into utterances,
// each utterance is uploaded to Groq's Whisper transcription endpoint
// (HTTP multipart/form-data), then the recognized text is sent to Groq's
// chat-completions endpoint with a Llama model to translate into the
// user-selected target language. Translated text flows out via the
// delegate's `didReceiveOutputTranscript`, and the view model's
// SpeechOutputService handles spoken playback via AVSpeechSynthesizer.
//
// Why Whisper + Llama (not Groq's /audio/translations endpoint):
//   Groq's audio/translations only outputs ENGLISH. Since the app
//   supports DE/ZH/JA/... as targets, we need a two-stage pipeline:
//   transcription (multilingual) followed by chat-based MT.
//
// Why on-device VAD (not server-side):
//   The transcription endpoint is one-shot HTTP, not streaming. We
//   accumulate PCM frames locally, run a simple RMS-energy VAD, and
//   flush each utterance as a WAV upload at end-of-speech.
//
// Docs:
//   https://console.groq.com/docs/speech-to-text
//   https://console.groq.com/docs/text-chat
final class GroqRealtimeService: NSObject, RealtimeTranslationProvider {

    let providerID: RealtimeProviderID = .groq

    weak var delegate: RealtimeTranslationDelegate?
    private(set) var targetLanguageCode: String
    private(set) var sessionIdentity = UUID()
    private var sourceLanguageCode: String = "en"
    private var qualityMode: GroqQualityMode = .fast

    // Credentials.
    private var apiKey: String?

    // Connection state — Groq is HTTP-only, so "connected" means "we
    // have valid credentials and are ready to send the first request".
    // The protocol-state machine is kept so the rest of the app
    // (UI badges, error banners, etc.) behaves consistently across
    // providers.
    private var phase: Phase = .idle
    private var chinaNetworkModeEnabled = false   // Groq has no China endpoint; field exists for protocol parity.

    // PCM accumulator + VAD state.
    private var pcmBuffer = Data()
    /// PCM samples consumed by the VAD so far (since we last flushed).
    /// Used to compute the on-device "utterance duration so far".
    private var consumedSamples: Int = 0
    /// Trailing-silence sample counter — counts frames whose RMS is
    /// below `groqVADSilenceRMSThreshold`. When this exceeds the
    /// silence-time window AND we already saw speech in the buffer,
    /// we declare end-of-utterance.
    private var trailingSilenceSamples: Int = 0
    /// Whether we've heard speech in the current utterance buffer. If
    /// we never see speech (just background noise), we don't send.
    private var sawSpeechThisUtterance: Bool = false

    private var receivedTranscriptDeltas = 0
    private var sentUtterances = 0
    private var droppedUtterances = 0
    /// Dedup guard for the *translated* output, mirroring iFLYTEK.
    private var lastDeliveredNormalized: String = ""
    /// Dedup guard for *recognized* (Whisper) output, BEFORE we hit
    /// Llama. Whisper has a well-documented failure mode where, when
    /// fed near-silent audio (or audio whose energy profile resembles
    /// what it just transcribed), it hallucinates a repeat of the
    /// previous turn's text instead of returning empty. The result
    /// reaches the user as a second, near-identical translated
    /// segment — and is hard for the downstream N-gram collapse to
    /// catch reliably because Llama streams the duplicate token by
    /// token through SSE. Catching it here, before Llama is even
    /// called, is cheaper (no API spend) and more reliable.
    private var lastWhisperRecognizedNormalized: String = ""
    /// Timestamp of the last accepted Whisper output, used to expire
    /// `lastWhisperRecognizedNormalized` so a legitimate repeat of
    /// the same phrase later in the session (e.g. "yes" twice with
    /// 10 seconds between) isn't blocked forever.
    private var lastWhisperRecognizedAt = Date.distantPast
    private let whisperDedupWindowSeconds: TimeInterval = 8

    private let serialQueue = DispatchQueue(label: "com.speechkey.groq")
    private let converter = AudioFormatConverter.shared
    private let httpSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    /// Free-form diagnostics surfaced into the app's debug report.
    let diagnosticSubject = PassthroughSubject<String, Never>()

    private enum Phase: Equatable {
        case idle
        case connected
        case disconnected
    }

    init(targetLanguageCode: String) {
        self.targetLanguageCode = targetLanguageCode
        super.init()
    }

    // MARK: - Provider protocol

    func configure(apiKey: String) {
        serialQueue.async { [weak self] in
            self?.apiKey = apiKey
        }
    }

    func updateTargetLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            self?.targetLanguageCode = code
        }
    }

    func updateSourceLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            self?.sourceLanguageCode = code
        }
    }

    /// Groq voices are iOS-TTS quality tiers (just like iFLYTEK) —
    /// applied by SpeechOutputService, not by Groq. No-op here.
    func setVoice(_ voice: String) { _ = voice }

    func setChinaNetworkModeEnabled(_ isEnabled: Bool) {
        serialQueue.async { [weak self] in
            self?.chinaNetworkModeEnabled = isEnabled
        }
    }

    /// Set the speed-vs-quality preset. Switching mid-recording is safe
    /// — the change applies to the NEXT utterance sent to Groq.
    func setQualityMode(_ mode: GroqQualityMode) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            if self.qualityMode != mode {
                self.qualityMode = mode
                self.diagnosticSubject.send("Groq mode → \(mode.rawValue) (\(mode.whisperModel), \(mode.llamaModel))")
            }
        }
    }

    func connect() {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            guard let key = self.apiKey, !key.isEmpty else {
                self.emit(state: .invalidAPIKey)
                self.emit(error: .apiKeyMissing)
                return
            }
            self.sessionIdentity = UUID()
            self.phase = .connected
            self.emit(state: .connected)
            self.emit(didConnect: ())
            self.publishHealth(quality: .good, event: "Groq ready (\(self.qualityMode.rawValue))", force: true)
            self.diagnosticSubject.send("Groq connected, mode=\(self.qualityMode.rawValue)")
        }
    }

    func disconnect() {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.phase = .idle
            self.resetUtteranceBuffer()
            self.emit(state: .idle)
            self.emit(disconnect: nil)
            self.publishHealth(quality: .offline, event: "Groq disconnected", force: true)
        }
    }

    func sendAudioData(_ data: Data) {
        // Resample to 16 kHz (Whisper's native input rate) before
        // buffering. Keeps payload size small and matches Groq's
        // recommended preprocessing.
        guard let resampled = converter.resamplePCM16Mono(
            data,
            from: Constants.Audio.sampleRate,
            to: Constants.API.groqInputSampleRate
        ) else { return }

        serialQueue.async { [weak self] in
            guard let self = self else { return }
            // Accept audio even pre-`.connected` — see the
            // OpenAITranscribeService.sendAudioData comment for the
            // full rationale. tl;dr: Groq is a stateless HTTP
            // service whose phase doesn't go .connected until the
            // first health probe round-trips, which used to eat
            // the user's first few seconds of speech.
            self.appendAndRunVAD(resampled)
        }
    }

    func refreshSession(reason: String) {
        // Stateless HTTP — nothing to refresh. We do flush the current
        // utterance buffer though, so a "drift" trigger from the view
        // model promptly closes off whatever was being accumulated.
        serialQueue.async { [weak self] in
            self?.diagnosticSubject.send("Groq refresh requested: \(reason)")
            self?.flushUtteranceIfAny(force: true)
        }
    }

    // MARK: - On-device VAD

    /// Append a PCM16 chunk to the current utterance buffer, scan it
    /// for speech vs silence, and flush when end-of-utterance is
    /// detected (or when the buffer exceeds `groqMaxUtteranceSeconds`).
    private func appendAndRunVAD(_ data: Data) {
        pcmBuffer.append(data)

        // Compute RMS over the new chunk.
        let rms = pcm16RMS(data)
        let sampleRate = Constants.API.groqInputSampleRate
        let sampleCount = data.count / MemoryLayout<Int16>.size
        consumedSamples += sampleCount

        if rms >= Constants.API.groqVADSpeechRMSThreshold {
            sawSpeechThisUtterance = true
            trailingSilenceSamples = 0
        } else if rms < Constants.API.groqVADSilenceRMSThreshold {
            trailingSilenceSamples += sampleCount
        } else {
            // In the hysteresis band — neither clearly speech nor
            // clearly silence. Don't count toward end-of-speech but
            // don't reset speech-seen flag either.
            trailingSilenceSamples = 0
        }

        // End-of-utterance detection: we've seen speech AND there's
        // been enough silence trailing it.
        let silenceSecondsAccumulated = Double(trailingSilenceSamples) / sampleRate
        if sawSpeechThisUtterance && silenceSecondsAccumulated >= Constants.API.groqVADSilenceSeconds {
            flushUtteranceIfAny(force: false)
            return
        }

        // Safety cap: if user is monologuing without pauses, flush
        // every `groqMaxUtteranceSeconds` so latency stays bounded
        // and payload doesn't exceed Groq's 25 MB limit.
        let utteranceSeconds = Double(consumedSamples) / sampleRate
        if utteranceSeconds >= Constants.API.groqMaxUtteranceSeconds {
            diagnosticSubject.send("Groq force-flushing utterance (max length \(Int(utteranceSeconds))s reached)")
            flushUtteranceIfAny(force: true)
        }
    }

    private func pcm16RMS(_ data: Data) -> Double {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Double = 0
        data.withUnsafeBytes { raw in
            guard let p = raw.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<sampleCount {
                let v = Double(p[i])
                sumSquares += v * v
            }
        }
        return (sumSquares / Double(sampleCount)).squareRoot()
    }

    /// Take the current PCM buffer, decide whether to ship it to
    /// Whisper, and reset state for the next utterance.
    private func flushUtteranceIfAny(force: Bool) {
        let sampleRate = Constants.API.groqInputSampleRate
        let utteranceSeconds = Double(consumedSamples) / sampleRate

        // Discard tiny utterances unless this is a forced flush — they
        // are typically clicks / single-syllable noises that just waste
        // Groq's 10-sec-minimum billing.
        if !force && utteranceSeconds < Constants.API.groqMinUtteranceSeconds {
            resetUtteranceBuffer()
            return
        }
        if !sawSpeechThisUtterance {
            resetUtteranceBuffer()
            return
        }

        // Snapshot + reset before kicking off the async upload so the
        // VAD can start accumulating the next utterance immediately.
        let pcmSnapshot = pcmBuffer
        resetUtteranceBuffer()

        guard let wav = makeWAV(pcm16Mono: pcmSnapshot, sampleRate: Int(sampleRate)) else {
            diagnosticSubject.send("Groq: WAV serialization failed (skip utterance)")
            droppedUtterances += 1
            return
        }
        sentUtterances += 1
        diagnosticSubject.send("Groq utterance \(sentUtterances) → Whisper (\(Int(utteranceSeconds * 1000))ms, \(wav.count / 1024)KB)")
        publishHealth(quality: .good, event: "Groq sent utterance \(sentUtterances)")

        transcribeAndTranslate(wavData: wav)
    }

    private func resetUtteranceBuffer() {
        pcmBuffer.removeAll(keepingCapacity: true)
        consumedSamples = 0
        trailingSilenceSamples = 0
        sawSpeechThisUtterance = false
    }

    // MARK: - WAV serialization
    //
    // 44-byte RIFF/WAVE header followed by raw PCM data. PCM16 mono.
    // Reference: http://soundfile.sapp.org/doc/WaveFormat/
    private func makeWAV(pcm16Mono pcm: Data, sampleRate: Int) -> Data? {
        let dataSize = UInt32(pcm.count)
        let totalSize = UInt32(36 + Int(dataSize))
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample) / 8
        let blockAlign: UInt16 = channels * bitsPerSample / 8

        var header = Data()
        header.append("RIFF".data(using: .ascii)!)
        header.appendLittleEndian(totalSize)
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        header.appendLittleEndian(UInt32(16))                  // PCM fmt chunk size
        header.appendLittleEndian(UInt16(1))                   // PCM format code
        header.appendLittleEndian(channels)
        header.appendLittleEndian(UInt32(sampleRate))
        header.appendLittleEndian(byteRate)
        header.appendLittleEndian(blockAlign)
        header.appendLittleEndian(bitsPerSample)
        header.append("data".data(using: .ascii)!)
        header.appendLittleEndian(dataSize)
        header.append(pcm)
        return header
    }

    // MARK: - Whisper + Llama HTTP pipeline

    private func transcribeAndTranslate(wavData: Data) {
        guard let apiKey = apiKey, !apiKey.isEmpty else {
            diagnosticSubject.send("Groq: missing API key on flush — skipping")
            return
        }
        let mode = qualityMode
        let srcLang = sourceLanguageCode
        let targetLang = targetLanguageCode

        whisperTranscribe(wavData: wavData, apiKey: apiKey, model: mode.whisperModel, sourceLang: srcLang) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let err):
                self.serialQueue.async {
                    self.diagnosticSubject.send("Groq Whisper error: \(err.localizedDescription)")
                    self.emit(error: .apiError("Groq STT failed: \(err.localizedDescription)"))
                }
            case .success(let recognizedText):
                guard !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.serialQueue.async {
                        self.diagnosticSubject.send("Groq Whisper: empty transcript, skipping translate")
                    }
                    return
                }
                // Whisper-hallucination guard: on near-silent or
                // ambiguous audio, Whisper sometimes returns a verbatim
                // repeat of the previous turn instead of an empty
                // string. Without this check it slips straight into
                // Llama, gets translated again, and the user sees the
                // same translation twice in the output card. We
                // compare against the last-seen Whisper output (with
                // an 8 s window so legitimate repeated phrases later
                // in the session still pass).
                let normalizedRecognized = self.normalize(recognizedText)
                let nowRecognized = Date()
                let withinWindow = nowRecognized.timeIntervalSince(self.lastWhisperRecognizedAt) < self.whisperDedupWindowSeconds
                if withinWindow && normalizedRecognized == self.lastWhisperRecognizedNormalized {
                    self.serialQueue.async {
                        self.diagnosticSubject.send("Groq Whisper: duplicate of previous turn (\(recognizedText.prefix(40))), skipping translate")
                    }
                    return
                }
                self.lastWhisperRecognizedNormalized = normalizedRecognized
                self.lastWhisperRecognizedAt = nowRecognized

                // On-device language detection always runs (cheap, ~µs)
                // — used by the UI's "detected language" indicator.
                // For auto-mode it also drives the effective `from`
                // language for the Llama translation step.
                let detected = LanguageDetector.detect(recognizedText)
                self.serialQueue.async {
                    self.diagnosticSubject.send("Groq Whisper → text (\(recognizedText.count) chars)" + (detected.map { ", detected=\($0)" } ?? ""))
                    self.emit(inputTranscript: recognizedText, phase: .final)
                    if let detected = detected {
                        self.emit(detectedSourceLanguage: detected)
                    }
                }
                // Effective source for the translation step: in auto
                // mode, use the detected language (or "en" fallback).
                // In manual mode, trust the user's pick.
                let effectiveSrc: String = {
                    if srcLang == "auto" { return detected ?? "en" }
                    return srcLang
                }()
                // Shortcut: source == target ⇒ no translation needed.
                if self.normalizeLang(effectiveSrc) == self.normalizeLang(targetLang) {
                    self.serialQueue.async {
                        self.deliverTranslated(recognizedText)
                    }
                    return
                }
                // Streaming Llama: emits each token-chunk as it arrives
                // from Groq via SSE. User sees the first translated word
                // ~150-300 ms after Whisper finishes instead of waiting
                // for the entire response. Each chunk flows through the
                // same `emit(outputTranscript:)` path the rest of the
                // app expects — TranscriptIngest dedup, LiveTranscript
                // append, sentence-flush, TTS — all work unchanged.
                Task { [weak self] in
                    guard let self = self else { return }
                    await self.llamaTranslateStreaming(
                        text: recognizedText,
                        apiKey: apiKey,
                        model: mode.llamaModel,
                        sourceLang: effectiveSrc,
                        targetLang: targetLang
                    )
                }
            }
        }
    }

    private enum GroqError: Error, LocalizedError {
        case malformedRequest
        case http(Int, String)
        case decoding(String)

        var errorDescription: String? {
            switch self {
            case .malformedRequest:   return "Failed to build request"
            case .http(let c, _):     return "HTTP \(c)"
            case .decoding(let why):  return "decode: \(why)"
            }
        }
    }

    /// Multipart upload to `/audio/transcriptions`. Returns recognized
    /// text in the source language.
    private func whisperTranscribe(wavData: Data,
                                   apiKey: String,
                                   model: String,
                                   sourceLang: String,
                                   completion: @escaping (Result<String, Error>) -> Void) {
        guard let url = URL(string: Constants.API.groqBaseURL + Constants.API.groqTranscriptionsPath) else {
            completion(.failure(GroqError.malformedRequest))
            return
        }
        let boundary = "----SpeechKeyGroq-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        // When the user picks "Auto-detect" as source, we OMIT the
        // `language` field entirely so Whisper does its own multilingual
        // detection. Sending `language: "auto"` would be a literal
        // language code error, and sending the previous fixed value
        // would force the wrong language on multilingual sessions.
        var fields: [String: String] = [
            "model": model,
            "response_format": "text",
            "temperature": "0"
        ]
        if sourceLang != "auto" && !sourceLang.isEmpty {
            fields["language"] = sourceLang
        }
        request.httpBody = buildMultipartBody(
            boundary: boundary,
            fields: fields,
            fileField: ("file", "audio.wav", "audio/wav", wavData)
        )

        let diag = diagnosticSubject
        let task = httpSession.dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, let data = data else {
                completion(.failure(GroqError.decoding("no response")))
                return
            }
            if http.statusCode != 200 {
                let snippet = String(data: data, encoding: .utf8) ?? "(non-utf8)"
                diag.send("Groq Whisper HTTP \(http.statusCode) body=\(snippet.prefix(300))")
                completion(.failure(GroqError.http(http.statusCode, snippet)))
                return
            }
            // response_format=text means the body IS the transcript.
            let text = String(data: data, encoding: .utf8) ?? ""
            completion(.success(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        task.resume()
    }

    /// Chat-completions call asking Llama to translate. We use a very
    /// strict system prompt to keep the model from getting "creative"
    /// — same lesson the OpenAI realtime integration learned the hard
    /// way (it once turned a technical convo into medical content).
    private func llamaTranslate(text: String,
                                apiKey: String,
                                model: String,
                                sourceLang: String,
                                targetLang: String,
                                completion: @escaping (Result<String, Error>) -> Void) {
        guard let url = URL(string: Constants.API.groqBaseURL + Constants.API.groqChatCompletionsPath) else {
            completion(.failure(GroqError.malformedRequest))
            return
        }
        let targetName = TranslationLanguage.language(for: targetLang).name
        let sourceName = TranslationLanguage.language(for: sourceLang).name

        // Tightened system prompt — every input token slows TTFT
        // (time-to-first-token) on Llama. The previous prompt was ~75
        // tokens; this one is ~30. We keep the critical rules ("only
        // output the translation, no preamble, no language tags") and
        // drop the verbose explanation. Empirically the 8B and 70B
        // Llama models obey the short form just as well.
        let systemPrompt = "Translate from \(sourceName) to \(targetName). Output only the \(targetName) translation, nothing else."

        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            // Lowered from 800 → 300. A single utterance translation
            // is at most ~150 tokens; the high cap was just wasted
            // potential generation budget that could feed into runaway
            // generation under unusual prompts.
            "max_tokens": 300,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user",   "content": text]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            completion(.failure(GroqError.malformedRequest))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData

        let diag = diagnosticSubject
        let task = httpSession.dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, let data = data else {
                completion(.failure(GroqError.decoding("no response")))
                return
            }
            if http.statusCode != 200 {
                let snippet = String(data: data, encoding: .utf8) ?? "(non-utf8)"
                diag.send("Groq Llama HTTP \(http.statusCode) body=\(snippet.prefix(300))")
                completion(.failure(GroqError.http(http.statusCode, snippet)))
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let firstChoice = choices.first,
                  let message = firstChoice["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                let snippet = String(data: data, encoding: .utf8) ?? ""
                diag.send("Groq Llama: couldn't extract content from body=\(snippet.prefix(200))")
                completion(.failure(GroqError.decoding("no content")))
                return
            }
            completion(.success(content.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        task.resume()
    }

    /// Streaming version of `llamaTranslate` — same endpoint, but with
    /// `stream: true` so Groq emits Server-Sent Events as each token
    /// is generated. We forward each `content` delta straight to the
    /// delegate via `emit(outputTranscript:)`, exactly like OpenAI
    /// Realtime does.
    ///
    /// Why this matters for perceived speed:
    ///   * Llama 8B-Instant generates ~500 tok/s on Groq. A ~50-token
    ///     translation takes ~100ms to generate end-to-end.
    ///   * Non-streaming: the client waits for ALL ~100ms of generation
    ///     PLUS network round-trip jitter (~200-500ms) before showing
    ///     anything. Total: 300-600ms with no UI update.
    ///   * Streaming: first token arrives ~50-150ms after request, then
    ///     the rest streams in real-time. User perceives a "live"
    ///     translation that types itself out.
    ///
    /// The trade-off: we lose the "translated everything atomically,
    /// here it is in one piece" semantic. But our LiveTranscript +
    /// SpeechOutputService already handle streamed deltas correctly
    /// for OpenAI, so the same path works here.
    @MainActor
    private func llamaTranslateStreaming(
        text: String,
        apiKey: String,
        model: String,
        sourceLang: String,
        targetLang: String
    ) async {
        guard let url = URL(string: Constants.API.groqBaseURL + Constants.API.groqChatCompletionsPath) else {
            self.serialQueue.async {
                self.diagnosticSubject.send("Groq Llama: malformed URL")
                self.emit(error: .apiError("Groq translation failed: bad URL"))
            }
            return
        }
        let targetName = TranslationLanguage.language(for: targetLang).name
        let sourceName = TranslationLanguage.language(for: sourceLang).name
        // Tightened from "Output only the translation" to also forbid
        // restating. Llama 8B Instant occasionally loops on inputs that
        // end mid-thought (the audio cut between utterances) — it
        // restarts the translation as if continuing. Explicit
        // negation in the system prompt helps even before sampling
        // penalties kick in.
        let systemPrompt = "Translate from \(sourceName) to \(targetName). Output exactly one translation, nothing else. Do not repeat or restate the translation under any circumstances."

        // Anti-loop tuning, all three working together:
        //   * `max_tokens: 150` — caps a single response. 150 tokens is
        //     ~90 English words, enough for any single utterance from
        //     our 4 s audio cap, but too small to fit two copies of
        //     a typical translation (~30 tok each).
        //   * `frequency_penalty: 0.5` — penalizes tokens that have
        //     appeared earlier in the generation. Pushes the sampler
        //     away from regenerating the same phrase.
        //   * `presence_penalty: 0.3` — milder, topic-level discouragement.
        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "max_tokens": 150,
            "frequency_penalty": 0.5,
            "presence_penalty": 0.3,
            "stream": true,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user",   "content": text]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            self.serialQueue.async {
                self.diagnosticSubject.send("Groq Llama: failed to serialize body")
                self.emit(error: .apiError("Groq translation failed: bad request"))
            }
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

        do {
            // URLSession.bytes streams the response body as it arrives.
            // We parse the SSE format on the fly: lines beginning with
            // "data: " carry one JSON chunk each, terminated by an empty
            // line. The final chunk is the literal string "data: [DONE]".
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                self.serialQueue.async {
                    self.diagnosticSubject.send("Groq Llama stream: no HTTP response")
                    self.emit(error: .apiError("Groq stream: no response"))
                }
                return
            }
            if http.statusCode != 200 {
                // On non-200, drain a bit of body to log the error.
                var snippet = ""
                for try await line in bytes.lines {
                    snippet += line
                    if snippet.count > 300 { break }
                }
                self.serialQueue.async {
                    self.diagnosticSubject.send("Groq Llama stream HTTP \(http.statusCode) body=\(snippet.prefix(300))")
                    self.emit(error: .apiError("Groq translation HTTP \(http.statusCode)"))
                }
                return
            }

            var accumulated = ""
            var firstTokenLogged = false
            let streamStartedAt = Date()

            for try await line in bytes.lines {
                // Skip empty separator lines.
                guard !line.isEmpty else { continue }
                // SSE comments start with ":" — ignore.
                guard !line.hasPrefix(":") else { continue }
                // SSE data lines: "data: {json}" or "data: [DONE]".
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let chunkData = payload.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: chunkData) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let firstChoice = choices.first else {
                    continue
                }
                // Streaming chat-completions: `delta.content` per chunk.
                guard let delta = firstChoice["delta"] as? [String: Any],
                      let content = delta["content"] as? String,
                      !content.isEmpty else {
                    continue
                }
                accumulated += content
                if !firstTokenLogged {
                    firstTokenLogged = true
                    let ttftMs = Int(Date().timeIntervalSince(streamStartedAt) * 1000)
                    self.serialQueue.async {
                        self.diagnosticSubject.send("Groq Llama stream: first token in \(ttftMs) ms")
                    }
                }
                // Bypass `deliverTranslated`'s exact-match-within-
                // window dedup here. Streaming token chunks (" you",
                // " is", " der") are very short and frequently recur
                // across utterances within the dedup window — using
                // the full-text dedup would falsely suppress legit
                // content. Cross-utterance and reconnect-replay
                // dedup still happens upstream in `TranscriptIngest`
                // which knows to ignore short fragments.
                self.serialQueue.async {
                    self.receivedTranscriptDeltas += 1
                    self.publishHealth(quality: .good, event: "Groq stream chunk")
                    self.emit(outputTranscript: content, phase: .delta)
                }
            }

            self.serialQueue.async {
                self.diagnosticSubject.send("Groq Llama stream done (\(accumulated.count) chars total)")
            }
        } catch {
            self.serialQueue.async {
                self.diagnosticSubject.send("Groq Llama stream error: \(error.localizedDescription)")
                self.emit(error: .apiError("Groq stream failed: \(error.localizedDescription)"))
            }
        }
    }

    private func buildMultipartBody(boundary: String,
                                    fields: [String: String],
                                    fileField: (name: String, filename: String, contentType: String, data: Data)) -> Data {
        var body = Data()
        let lineBreak = "\r\n"
        for (name, value) in fields {
            body.append("--\(boundary)\(lineBreak)".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\(lineBreak)\(lineBreak)".data(using: .utf8)!)
            body.append("\(value)\(lineBreak)".data(using: .utf8)!)
        }
        body.append("--\(boundary)\(lineBreak)".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(fileField.name)\"; filename=\"\(fileField.filename)\"\(lineBreak)".data(using: .utf8)!)
        body.append("Content-Type: \(fileField.contentType)\(lineBreak)\(lineBreak)".data(using: .utf8)!)
        body.append(fileField.data)
        body.append("\(lineBreak)--\(boundary)--\(lineBreak)".data(using: .utf8)!)
        return body
    }

    // MARK: - Delivery + helpers

    private func deliverTranslated(_ text: String) {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return }
        if normalized == lastDeliveredNormalized { return }
        lastDeliveredNormalized = normalized
        receivedTranscriptDeltas += 1
        publishHealth(quality: .good, event: "Groq translated text")
        emit(outputTranscript: text, phase: .final)
    }

    private func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.trimmingCharacters(in: .punctuationCharacters)
        return stripped.lowercased()
    }

    /// Normalize an ISO/UN language code so we can do source==target
    /// comparison without false negatives from "zh" vs "zh-CN" etc.
    private func normalizeLang(_ code: String) -> String {
        let lower = code.lowercased()
        if lower.hasPrefix("zh") { return "zh" }
        return String(lower.prefix(2))
    }

    // MARK: - Emit helpers (same shape as iFLYTEK / OpenAI)

    private func emit(state: APIConnectionState) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didChangeConnectionState: state)
        }
    }
    private func emit(error: AppError) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didEncounterError: error)
        }
    }
    private func emit(didConnect: Void) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidConnect(self)
        }
    }
    private func emit(disconnect error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeServiceDidDisconnect(self, error: error)
        }
    }
    private func emit(outputTranscript text: String, phase: TranscriptEventPhase = .delta) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveOutputTranscript: text, phase: phase, sessionID: eventSessionID)
        }
    }
    private func emit(inputTranscript text: String, phase: TranscriptEventPhase = .delta) {
        let eventSessionID = sessionIdentity
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didReceiveInputTranscript: text, phase: phase, sessionID: eventSessionID)
        }
    }

    private func emit(detectedSourceLanguage code: String) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didDetectSourceLanguage: code)
        }
    }

    private func publishHealth(quality: ConnectionQuality, event: String, force: Bool = false) {
        let health = RealtimeConnectionHealth(
            quality: quality,
            latencyMs: nil,
            queuedAudioChunks: 0,
            droppedAudioChunks: droppedUtterances,
            reconnectAttempts: 0,
            lastEventDescription: event,
            sentAudioChunks: sentUtterances,
            receivedOutputAudioChunks: 0,
            receivedTranscriptDeltas: receivedTranscriptDeltas
        )
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didUpdateHealth: health)
        }
    }
}

// Little-endian append helper for the WAV header builder above.
private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { self.append(contentsOf: $0) }
    }
}
