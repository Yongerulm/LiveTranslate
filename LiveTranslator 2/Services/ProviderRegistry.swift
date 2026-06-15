import Foundation
import Combine

/// Scaffolding for the next-generation provider model: per-pipeline-
/// stage routing. Today the app picks ONE active `RealtimeTranslationProvider`
/// and every stage of the translation pipeline (STT, MT, TTS) is bound
/// to that provider's implementation. The `ProviderRegistry` introduced
/// here is the foundation for hybrid pipelines like:
///
///     STT  → Groq Whisper
///     MT   → OpenAI Realtime
///     TTS  → iOS AVSpeechSynthesizer
///
/// and automatic failover ("if Groq Whisper fails 3× in a row, fall
/// back to iFLYTEK IAT for STT until it recovers").
///
/// **This file is scaffolding** — no current code reads from
/// `ProviderRegistry` yet. The existing `activeProviderID + activeRealtimeService`
/// path remains the source of truth. The registry is here so the
/// abstractions exist when we wire the next feature wave.

/// Stages a translation pipeline can be split into.
///
/// Note: not every provider implements every stage. The matrix lives
/// in `ProviderCapabilityIndex` below.
enum PipelineStage: String, Codable, CaseIterable, Identifiable {
    /// Speech-to-text recognition of the user's input.
    case speechRecognition
    /// Translation of text from source to target language.
    case machineTranslation
    /// Text-to-speech synthesis of the translated text. iOS native
    /// AVSpeechSynthesizer covers this for every provider today;
    /// future Groq/Orpheus/etc. TTS would slot in here.
    case textToSpeech
    /// Summarization / structured output over a saved transcript.
    case summary

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .speechRecognition:  return "Speech Recognition"
        case .machineTranslation: return "Translation"
        case .textToSpeech:       return "Text-to-Speech"
        case .summary:            return "Summary"
        }
    }
}

// MARK: - Capability protocols
//
// These split the monolithic `RealtimeTranslationProvider` protocol into
// stage-sized pieces. A real-realtime provider like OpenAI bundles all
// three stages internally; pipeline providers like Groq/iFLYTEK
// implement them across multiple HTTP/WebSocket calls.
//
// Existing service classes ALREADY conform to `RealtimeTranslationProvider`
// which bundles everything together — so for now these are just markers
// that document intent. The next refactor will narrow service classes
// to only the capabilities they actually deliver.

/// Marker for services that can recognize speech (PCM audio in → text out).
protocol SpeechRecognizerCapable: AnyObject {
    var providerID: RealtimeProviderID { get }
}

/// Marker for services that can translate text from source → target.
protocol TextTranslatorCapable: AnyObject {
    var providerID: RealtimeProviderID { get }
}

/// Marker for services that can synthesize speech from translated text.
/// iOS' `AVSpeechSynthesizer` is the default everyone uses; future
/// custom TTS slots in here.
protocol SpeechSynthesizerCapable: AnyObject {
    var providerID: RealtimeProviderID { get }
}

// MARK: - Capability index
//
// Hard-coded table of which provider can serve which pipeline stage.
// Could be derived from runtime probes later, but a static lookup is
// fine for the current four providers.

enum ProviderCapabilityIndex {

    static func providers(for stage: PipelineStage) -> [RealtimeProviderID] {
        switch stage {
        case .speechRecognition:
            // All wired-up providers can recognize speech.
            return [.openAI, .openAITranscribe, .iflytek, .groq, .gemini, .qwen]
        case .machineTranslation:
            // Same — every realtime/pipeline provider does its own MT.
            return [.openAI, .openAITranscribe, .iflytek, .groq, .gemini, .qwen]
        case .textToSpeech:
            // OpenAI Realtime, Gemini, and Qwen stream their own
            // synthesized audio. OpenAI Cheap, Groq, and iFLYTEK return
            // text only → iOS AVSpeechSynthesizer is implicit, not
            // listed as a "provider" choice yet.
            return [.openAI, .gemini, .qwen]
        case .summary:
            // Summaries today are an OpenAI-only feature (uses the same
            // OpenAI key, so .openAITranscribe also qualifies). Future:
            // Claude and Groq Llama would both serve well here.
            return [.openAI, .openAITranscribe]
        }
    }

    static func canServe(_ provider: RealtimeProviderID, stage: PipelineStage) -> Bool {
        providers(for: stage).contains(provider)
    }
}

// MARK: - Routing presets

/// Curated routing configurations. Default is `.unified` (today's
/// behaviour: one provider runs every stage). Power users can later
/// pick `.custom` and assign a provider per stage.
enum ProviderRoutingPreset: String, Codable, CaseIterable, Identifiable {
    case unified           // Current default: single provider serves all stages.
    case fastest           // Minimize end-to-end latency.
    case cheapest          // Minimize $ per minute.
    case bestQuality       // Maximize translation quality.
    case custom            // User-selected per stage.

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .unified:     return "Single provider"
        case .fastest:     return "Fastest"
        case .cheapest:    return "Cheapest"
        case .bestQuality: return "Best quality"
        case .custom:      return "Custom"
        }
    }

    /// Concrete per-stage assignment for this preset. Returns nil for
    /// `.unified` (no override; the app's `activeProviderID` rules).
    /// Returns nil for `.custom` (caller supplies their own map).
    var assignment: [PipelineStage: RealtimeProviderID]? {
        switch self {
        case .unified, .custom:
            return nil
        case .fastest:
            return [
                .speechRecognition:  .groq,    // Groq Whisper-Turbo is by far the fastest STT
                .machineTranslation: .groq,    // Llama-8B-instant: ~150ms
                .textToSpeech:       .openAI,  // (placeholder; iOS TTS is implicit)
                .summary:            .openAI
            ]
        case .cheapest:
            return [
                .speechRecognition:  .iflytek, // 1M chars/day free
                .machineTranslation: .iflytek,
                .textToSpeech:       .openAI,
                .summary:            .openAI
            ]
        case .bestQuality:
            return [
                .speechRecognition:  .openAI,  // GPT-realtime has the best ASR quality observed
                .machineTranslation: .openAI,
                .textToSpeech:       .openAI,
                .summary:            .openAI
            ]
        }
    }
}

// MARK: - ProviderRegistry

/// Owns the current routing configuration. Today there's no UI to set
/// per-stage routing, so the registry's `assignment` stays empty and
/// callers fall back to `activeProviderID`. Once the UI grows a
/// "Routing" page, this is where the saved selection will live.
@MainActor
final class ProviderRegistry: ObservableObject {

    @Published private(set) var preset: ProviderRoutingPreset = .unified
    @Published private(set) var customAssignment: [PipelineStage: RealtimeProviderID] = [:]

    /// The active resolved assignment given the current preset +
    /// fallback to the unified provider.
    func provider(for stage: PipelineStage, fallback: RealtimeProviderID) -> RealtimeProviderID {
        if let explicit = preset.assignment?[stage] {
            return explicit
        }
        if preset == .custom, let custom = customAssignment[stage] {
            return custom
        }
        return fallback
    }

    func setPreset(_ next: ProviderRoutingPreset) {
        preset = next
    }

    func setCustom(stage: PipelineStage, provider: RealtimeProviderID) {
        customAssignment[stage] = provider
    }
}
