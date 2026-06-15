import Foundation

struct TranscriptModel: Identifiable {
    let id = UUID()
    var spokenInputText: String
    var pinyinText: String
    var englishText: String
    var isFinal: Bool
}

enum RealtimeEvent: Decodable {
    case sessionUpdated
    case responseAudioTranscriptDelta(delta: String)
    case responseDone
    case error(message: String)
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type
        case delta
        case message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "session.updated":
            self = .sessionUpdated
        case "response.audio_transcript.delta":
            let delta = try container.decode(String.self, forKey: .delta)
            self = .responseAudioTranscriptDelta(delta: delta)
        case "response.done":
            self = .responseDone
        case "error":
            let message = try container.decode(String.self, forKey: .message)
            self = .error(message: message)
        default:
            self = .unknown
        }
    }
}

enum RecordingState: Equatable {
    case idle
    case recording
    case processing
    case error(String)
}

enum APIConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case disconnected
    case invalidAPIKey
    case serverUnreachable
    case error(String)
}

enum NetworkConnectionState: Equatable {
    case online
    case offline
}

enum AudioCaptureInterruption: Equatable {
    case began
    case ended(shouldResume: Bool)
    case mediaServicesReset
}

enum TranslationActivityState: Equatable {
    case idle
    case listening
    case translating
    case speaking
    case error
}

enum TranscriptEventPhase: Equatable {
    /// Provider is streaming incremental delta tokens. Append to the current
    /// partial buffer.
    case delta
    /// Provider is sending the full currently-recognized partial. Replace the
    /// current partial buffer instead of appending it.
    case partial
    /// Provider has finalized the utterance/segment. Commit once and clear
    /// any corresponding partial.
    case final
}

/// Discrete font sizes for the live-translation transcript area.
/// User-selectable from Settings → General. Persisted via UserDefaults.
/// The `pointSize` value is the actual SwiftUI `.font(.system(size:))`
/// value applied to both committed segments and the streaming buffer.
enum LiveTranslationFontSize: String, Codable, CaseIterable, Identifiable {
    case small
    case medium
    case large
    case extraLarge

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .small:      return "Small"
        case .medium:     return "Medium"
        case .large:      return "Large"
        case .extraLarge: return "Extra Large"
        }
    }

    var pointSize: CGFloat {
        switch self {
        case .small:      return 20
        case .medium:     return 23
        case .large:      return 26   // historical default — matches the original hard-coded size
        case .extraLarge: return 32
        }
    }
}

enum AudioActivityState: Equatable {
    case inactive
    case microphoneActive
    case audioDetected
    case noAudio
}

/// How translated text becomes audible to the user. The three modes trade
/// off latency, voice consistency, and bandwidth differently:
///
/// - `.off`              — no spoken output, lowest latency, captions only.
/// - `.onDevice`         — `AVSpeechSynthesizer` speaks each sentence as it
///                         arrives. Voice is fixed per target language,
///                         no bandwidth cost for audio, works offline. Adds
///                         ~1–2 s sentence-level delay vs. the screen text.
/// - `.serverStreaming`  — the realtime API streams synthesized PCM audio
///                         alongside the transcript. Lowest perceptual gap
///                         between word and sound, but on OpenAI's
///                         `/v1/realtime/translations` endpoint the voice
///                         is chosen server-side and rotates between
///                         responses (the `audio.output.voice` field is
///                         rejected — confirmed in `OpenAIRealtimeService`).
///
/// Persisted under `speechOutputModeKey` (rawValue). Migration from the
/// legacy `spokenTranslationEnabled_v2` Bool: `true` → `.onDevice` (new
/// default — fixed voice was the missing piece users actually wanted),
/// `false` → `.off`.
enum SpeechOutputMode: String, Codable, CaseIterable, Identifiable {
    case off
    case onDevice
    case serverStreaming
    case elevenLabs
    case miniMax

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off:             return "Off"
        case .onDevice:        return "iOS Voice"
        case .serverStreaming: return "OpenAI Voice"
        case .elevenLabs:      return "ElevenLabs Voice"
        case .miniMax:         return "MiniMax Voice"
        }
    }

    /// One-line description shown under the Picker so the user can pick
    /// without having to read a docs page.
    var shortDescription: String {
        switch self {
        case .off:
            return "Text only on screen. Note: OpenAI Realtime always generates audio on the server side — switching this off does NOT lower your OpenAI bill on that provider. For cheaper text-only translation, switch the active provider to OpenAI Cheap, Groq, or iFLYTEK."
        case .onDevice:
            return "Built-in iOS voice. Fixed per language, offline, free. Spoken sentence-by-sentence with a 1–2 s delay vs. text. (OpenAI Realtime still bills for server audio even with this on — provider charge is independent of how the audio is rendered.)"
        case .serverStreaming:
            return "Neural voice streamed from OpenAI. Lowest audio gap, but the voice rotates between responses and consumes extra tokens/bandwidth."
        case .elevenLabs:
            return "Premium ElevenLabs synthesis — most natural voices available. Requires an ElevenLabs API key (configure it under AI Providers → ElevenLabs). Spoken sentence-by-sentence, ~500 ms first-audio latency. Counts against your ElevenLabs character quota."
        case .miniMax:
            return "MiniMax T2A v2 synthesis — China-friendly alternative to ElevenLabs. Particularly strong on Mandarin and other Asian languages. Requires API Key AND Group ID (configure both under AI Providers → MiniMax). Counts against your MiniMax quota."
        }
    }

    /// `true` when this mode requires the realtime PCM engine in
    /// `SpeechOutputService` to be primed. `.serverStreaming` (provider
    /// native audio), `.elevenLabs`, and `.miniMax` (both REST-synth
    /// PCM at 24 kHz) share the same playback path, so all three keep
    /// the engine alive.
    var usesServerAudio: Bool {
        self == .serverStreaming || self == .elevenLabs || self == .miniMax
    }

    /// `true` when this mode routes deltas through `AVSpeechSynthesizer`.
    var usesOnDeviceTTS: Bool { self == .onDevice }

    /// `true` when this mode synthesizes via ElevenLabs' REST API. The
    /// service uses this to know whether to call ElevenLabs in addition
    /// to (or instead of) the provider's native audio stream.
    var usesElevenLabs: Bool { self == .elevenLabs }

    /// `true` when this mode synthesizes via MiniMax's T2A v2 REST
    /// API. Parallel to `usesElevenLabs` — the service uses this to
    /// route the sentence-by-sentence synth call to the MiniMax
    /// client rather than ElevenLabs.
    var usesMiniMax: Bool { self == .miniMax }

    /// `true` when the user actually wants the TRANSLATION PROVIDER to
    /// stream native audio. Distinct from `usesServerAudio` — that
    /// just asks "does the audio engine need to run?". Even in
    /// `.elevenLabs` / `.miniMax` the engine runs, but we synthesize
    /// ourselves and don't want the provider to bill us for audio
    /// bytes we'd discard. Only `.serverStreaming` actually consumes
    /// provider audio.
    var wantsProviderNativeAudio: Bool { self == .serverStreaming }
}

/// Per-provider choice for HOW translated text becomes audible when the
/// active translator can't synthesize speech itself. Stored as a small
/// dictionary on `TranslationViewModel` keyed by `RealtimeProviderID`,
/// so the user's "use ElevenLabs for iFLYTEK" pick survives a switch
/// to Groq (which can have its own independent preference).
///
/// Only meaningful for text-only providers (iFLYTEK, Groq, OpenAI
/// Cheap, etc.). Native-audio providers (OpenAI Realtime, Qwen,
/// Gemini) ignore the preference at runtime — the model's own voice
/// stream is always used when audio is enabled.
/// Section 1 (Phase 3) — explicit audio routing preference for the
/// microphone input. Lets users override iOS' "auto-route to
/// whatever device is connected" default, which silently switches
/// AirPods / Bluetooth headsets into low-quality HFP duplex mode
/// when the user really just wanted them as a playback target.
///
/// Stored as a String rawValue under `audio.inputSourcePreference_v1`
/// in UserDefaults.
enum AudioInputPreference: String, Codable, CaseIterable, Identifiable {
    /// iOS picks (current behaviour). When headphones with a mic
    /// are connected, iOS routes the mic AND playback through the
    /// headset — usually downgrading the connection to HFP and
    /// halving the sample rate.
    case automatic
    /// Force the iPhone's built-in microphone. Playback can still
    /// go to headphones; this only locks the INPUT. Recommended
    /// when using AirPods primarily for playback.
    case iPhoneMic
    /// Explicitly use the headset microphone (legacy behaviour
    /// for users who genuinely want headset duplex).
    case headsetMic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic:  return "Automatic"
        case .iPhoneMic:  return "iPhone Microphone"
        case .headsetMic: return "Headset Microphone"
        }
    }
}

/// Section 1.1 (Phase 3) — explicit OUTPUT-route preference for
/// translation audio playback. Sister enum to `AudioInputPreference`.
///
///   * `.automatic` (default) — iOS picks. With
///     `.defaultToSpeaker` set on the session category, that means:
///     speaker if nothing's plugged in, headphones if they are. This
///     is what most users want.
///   * `.iPhoneSpeaker` — hard-force playback through the built-in
///     loudspeaker even when headphones are connected. Handy for
///     showing a translation to someone next to you without
///     handing them an earpiece.
///   * `.headphones` — disable the `.defaultToSpeaker` override so
///     iOS routes to whatever external playback device is connected;
///     if nothing is connected, the receiver (ear-piece) is used,
///     not the loudspeaker. Useful for private listening.
///
/// Stored under `audio.outputPreference_v1` in UserDefaults.
enum AudioOutputPreference: String, Codable, CaseIterable, Identifiable {
    case automatic
    case iPhoneSpeaker
    case headphones

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic:     return "Automatic"
        case .iPhoneSpeaker: return "iPhone Speaker"
        case .headphones:    return "Headphones"
        }
    }
}

/// User-facing override for the app's visual color scheme. `.system`
/// follows the device-wide Settings → Display & Brightness choice;
/// `.light` and `.dark` pin the app regardless of system. Stored as
/// a String rawValue under `app.colorSchemePreference_v1` in
/// UserDefaults and applied at the root scene via
/// `.preferredColorScheme(...)`.
///
/// SpeechKey shipped a hardcoded dark-only look for the first few
/// builds (see the `.preferredColorScheme(.dark)` call in
/// `AppRootView`). This enum is what lets the user opt out without
/// our visual layer fighting the system's tinting in unexpected
/// ways.
enum ColorSchemePreference: String, Codable, CaseIterable, Identifiable {
    /// Follow the device's system-wide light/dark setting (the
    /// platform-default behaviour for most apps).
    case system
    /// Pin to light mode regardless of system setting.
    case light
    /// Pin to dark mode regardless of system setting (historical
    /// default — preserved for users who already chose this look).
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }
}

enum VoicePreference: String, Codable, CaseIterable, Identifiable {
    /// AVSpeechSynthesizer on-device voice. Free, offline, fixed-per-
    /// language. The default for text-only providers.
    case iosVoice
    /// ElevenLabs REST synthesis. Requires an ElevenLabs API key
    /// configured under AI Providers → ElevenLabs. Falls back to
    /// `.iosVoice` at runtime if the key is missing so the user
    /// hears SOMETHING rather than silence.
    case elevenLabs
    /// MiniMax T2A v2 REST synthesis. Requires BOTH an API key AND
    /// a Group ID configured under AI Providers → MiniMax. Falls
    /// back to `.iosVoice` at runtime if either is missing.
    case miniMax

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .iosVoice:   return "iOS Voice"
        case .elevenLabs: return "ElevenLabs Voice"
        case .miniMax:    return "MiniMax Voice"
        }
    }
}

/// User-facing knob that controls the trade-off between perceived translation
/// latency and connection stability. It tunes both the local capture buffer
/// (how big a chunk we collect before sending) and the AVAudioSession's
/// preferred I/O buffer duration (how fast the hardware delivers frames).
enum AudioLatencyMode: String, Codable, CaseIterable, Identifiable {
    case lowLatency
    case balanced
    case stable

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lowLatency: return "Low Latency"
        case .balanced:   return "Balanced"
        case .stable:     return "Stable"
        }
    }

    var shortDescription: String {
        switch self {
        case .lowLatency: return "~21 ms chunks — snappiest, best on strong networks."
        case .balanced:   return "~43 ms chunks — good default for most networks incl. VPN."
        case .stable:     return "~85 ms chunks — most robust on weak or unstable connections."
        }
    }

    /// Frames per tap buffer (at the hardware sample rate). Smaller = the
    /// realtime endpoint receives audio sooner, so the translation starts
    /// streaming back sooner.
    var bufferSize: UInt32 {
        switch self {
        case .lowLatency: return 1024
        case .balanced:   return 2048
        case .stable:     return 4096
        }
    }

    /// AVAudioSession preferred I/O buffer duration (seconds). iOS aligns
    /// to its supported values internally.
    var preferredIOBufferDuration: Double {
        switch self {
        case .lowLatency: return 0.01
        case .balanced:   return 0.02
        case .stable:     return 0.04
        }
    }
}

enum ConnectionQuality: String, Codable, Equatable {
    case excellent = "Excellent"
    case good = "Good"
    case degraded = "Degraded"
    case reconnecting = "Reconnecting"
    case offline = "Offline"
}

struct RealtimeConnectionHealth: Codable, Equatable {
    var quality: ConnectionQuality
    var latencyMs: Int?
    var queuedAudioChunks: Int
    var droppedAudioChunks: Int
    var reconnectAttempts: Int
    var lastEventDescription: String
    var sentAudioChunks: Int = 0
    var receivedOutputAudioChunks: Int = 0
    var receivedTranscriptDeltas: Int = 0

    static let idle = RealtimeConnectionHealth(
        quality: .offline,
        latencyMs: nil,
        queuedAudioChunks: 0,
        droppedAudioChunks: 0,
        reconnectAttempts: 0,
        lastEventDescription: "Idle",
        sentAudioChunks: 0,
        receivedOutputAudioChunks: 0,
        receivedTranscriptDeltas: 0
    )
}

// MARK: - Live transcript

/// A finalized transcript segment. Once a segment is finalized (sentence-ending
/// punctuation reached, or the live segment grows beyond a soft cap) it is
/// frozen as an immutable string and rendered as its own SwiftUI row inside a
/// `LazyVStack`. This is the key optimization that prevents the entire
/// transcript from being re-laid out on every streaming delta.
struct TranscriptSegment: Identifiable, Equatable {
    let id: UUID
    var text: String
    /// 2-letter source language code observed for this segment (e.g.
    /// "en", "de", "zh"). Optional because legacy segments saved
    /// before this field existed simply have no language metadata,
    /// and segments produced by providers that don't surface
    /// language info also leave this nil. UI uses this to render a
    /// flag marker on the *first* segment of a language run in
    /// multilingual conversations.
    var sourceLanguage: String?

    init(id: UUID = UUID(), text: String, sourceLanguage: String? = nil) {
        self.id = id
        self.text = text
        self.sourceLanguage = sourceLanguage
    }
}

/// Append-only live transcript with a tail buffer that flushes into segments
/// whenever a sentence boundary is detected.
struct LiveTranscript: Equatable {
    private(set) var segments: [TranscriptSegment] = []
    /// The currently streaming, un-finalized text (last partial sentence).
    private(set) var streaming: String = ""
    /// Source language ISO code that should be attached to the NEXT
    /// segment(s) that flush out of `streaming`. Updated by the view
    /// model via `setCurrentSourceLanguage(_:)` whenever a service
    /// emits a `didDetectSourceLanguage` callback. Lets the saved
    /// transcript preserve per-segment language metadata for
    /// multilingual conversations.
    var currentSourceLanguage: String?

    private static let sentenceTerminators: Set<Character> = [
        ".", "!", "?", "\n", "。", "！", "？", "；", ";"
    ]

    var isEmpty: Bool {
        segments.isEmpty && streaming.isEmpty
    }

    /// Visible streaming text for the view layer. Returns "" whenever
    /// the streaming buffer would render as a visible duplicate of the
    /// last committed segment — same approach that catches the
    /// OpenAI Realtime pause-pattern where the model emits a fresh
    /// translation into `streaming` that happens to match the segment
    /// we just sealed.
    ///
    /// Why render-side instead of state-mutation: state-mutation
    /// (clearing `streaming` from `collapseAdjacentRepetitions` etc.)
    /// has race conditions and edge cases — some delta arrival
    /// patterns leave the duplicate in `streaming` until the next
    /// delta forces a recheck. The view-layer check is unconditional:
    /// every render, if `streaming` is a normalized duplicate of the
    /// last segment, it is hidden. When new deltas arrive and change
    /// the buffer's content, the check naturally returns the buffer
    /// to visibility.
    var streamingVisibleText: String {
        guard !streaming.isEmpty else { return "" }
        guard let last = segments.last else {
            Self.trace("vis EVAL no-segments → return streaming len=\(streaming.count)")
            return streaming
        }
        let streamKey = TranscriptTextNormalizer.dedupKey(streaming)
        guard !streamKey.isEmpty else {
            Self.trace("vis EVAL empty-key → return streaming len=\(streaming.count)")
            return streaming
        }
        let lastKey = TranscriptTextNormalizer.dedupKey(last.text)
        let exactMatch = streamKey == lastKey
        let prefixMatch = streamKey.count >= 8 && lastKey.hasPrefix(streamKey)
        Self.trace(
            "vis EVAL exact=\(exactMatch) prefix=\(prefixMatch) " +
            "streamLen=\(streaming.count) lastLen=\(last.text.count) " +
            "streamKey=\"\(Self.preview(streamKey, limit: 40))\" " +
            "lastKey=\"\(Self.preview(lastKey, limit: 40))\" " +
            "stream=\"\(Self.preview(streaming))\" " +
            "last=\"\(Self.preview(last.text))\""
        )
        // Exact normalized match — full duplicate sitting in streaming.
        if exactMatch { return "" }
        // Streaming is a prefix of the last segment (re-emit truncated
        // mid-sentence by a pause).
        if prefixMatch { return "" }
        return streaming
    }

    var fullText: String {
        var parts: [String] = []
        parts.reserveCapacity(segments.count + 1)
        for segment in segments {
            parts.append(segment.text)
        }
        if !streaming.isEmpty {
            parts.append(streaming)
        }
        return parts.joined(separator: " ")
    }

    var lastRenderedLine: String? {
        if !streaming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return streaming
        }
        return segments.last?.text
    }

    var totalCharacterCount: Int {
        var total = streaming.count
        for segment in segments {
            total += segment.text.count
        }
        return total
    }

    mutating func append(_ delta: String) {
        let normalizedDelta = TranscriptTextNormalizer.normalizeStreamingDelta(
            delta,
            isAtStart: streaming.isEmpty
        )
        guard !normalizedDelta.isEmpty else {
            Self.trace("append SKIP empty-after-normalize raw=\"\(Self.preview(delta))\"")
            return
        }
        Self.trace(
            "append delta-len=\(normalizedDelta.count) " +
            "streaming-pre=\(streaming.count) segments=\(segments.count) " +
            "raw=\"\(Self.preview(normalizedDelta))\""
        )
        streaming.append(normalizedDelta)
        streaming = TranscriptTextNormalizer.normalizeStreamingBuffer(streaming)
        // Model-loop guard: GPT-realtime occasionally degenerates into
        // a repetition loop where it re-emits the same translated
        // sentence multiple times in a single turn. The per-delta
        // dedup at the ingest layer can't catch this because the
        // individual deltas (word-level fragments) are each unique;
        // only their *concatenation* is repetitive. We collapse
        // adjacent N-gram repetitions in the streaming buffer right
        // here so the user never sees the loop, regardless of which
        // provider produced it.
        let streamingBeforeCollapse = streaming.count
        collapseAdjacentRepetitions()
        if streaming.count != streamingBeforeCollapse {
            Self.trace("append collapse trimmed streaming \(streamingBeforeCollapse)→\(streaming.count)")
        }
        flushFinishedSentences()
        capSize()
    }

    /// Replace the currently rendered partial text. Used by providers that
    /// emit "current best hypothesis" strings rather than token deltas.
    mutating func replacePartial(_ text: String) {
        streaming = TranscriptTextNormalizer.normalize(text)
        collapseAdjacentRepetitions()
        capSize()
    }

    /// Detect and collapse adjacent identical word-sequences of >= 6
    /// words across the recent transcript tail. Greedy from longest to
    /// shortest: if the tail ends with "X Y X Y" where X+Y is >= 6
    /// words, we truncate so only "X Y" remains visible. Single
    /// legitimate sentence repetitions (e.g. user emphatically saying
    /// "no, no") stay through because the threshold is 6 words. The
    /// threshold is conservative so genuine natural repetitions in
    /// conversation pass through, but the model-loop case (translating
    /// one sentence then echoing it 3–5×) is reliably caught.
    ///
    /// Crucially, the scan looks across the **boundary** between the
    /// last sealed segment and the current streaming buffer. The
    /// in-streaming-only check used to miss the post-`sealStreaming`
    /// case: `stopRecording` seals whatever is in `streaming` into a
    /// segment, but the Realtime socket stays alive, so any in-flight
    /// deltas the server hasn't sent yet land in a *fresh* streaming
    /// buffer — re-emitting content that was already committed to the
    /// previous segment. With only the in-streaming scan, that showed
    /// up as a visible duplicate (segment + identical streaming).
    /// Now we treat `(lastSegment.suffix + streaming)` as one logical
    /// tail for matching, but only ever trim from `streaming` —
    /// sealed segments are never rewritten.
    private mutating func collapseAdjacentRepetitions() {
        // Cap how far back into the last segment we look. We only care
        // about sentence-scale repetition, not whole-paragraph echoes —
        // and capping keeps this O(n) on `streaming` instead of growing
        // with total session length.
        let maxSegmentLookbackWords = 60

        let segmentTailWords: [String] = {
            guard let last = segments.last else { return [] }
            let allSegWords = last.text
                .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
                .map(String.init)
            if allSegWords.count <= maxSegmentLookbackWords {
                return allSegWords
            }
            return Array(allSegWords.suffix(maxSegmentLookbackWords))
        }()

        // Tokenize streaming the same way — word arrays let a different
        // punctuation/whitespace cadence between repetitions still count
        // as identical.
        let streamingWords = streaming
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map(String.init)

        let segmentBoundary = segmentTailWords.count
        let combinedOriginal = segmentTailWords + streamingWords
        guard combinedOriginal.count >= 12 else { return }   // need at least 2 × 6 words

        // Normalized projection used only for the equality check. We
        // strip outer punctuation and lowercase per token so that
        // `"weiter."` (already flushed into a segment, terminator
        // attached) compares equal to `"weiter"` (still streaming, no
        // terminator yet) — and likewise for `"Yes,"` vs `"yes"`. The
        // original tokens are preserved for reassembly so the visible
        // text keeps its formatting.
        let combinedNormalized = combinedOriginal.map(Self.normalizeForCollapse)

        // Largest meaningful window first. If we find a repeat, truncate.
        // The window can't exceed combined.count / 2 — anything larger
        // can't have a clean adjacent pair.
        let maxWindow = combinedOriginal.count / 2
        for window in stride(from: maxWindow, through: 6, by: -1) {
            let endIdx = combinedOriginal.count
            let midIdx = endIdx - window
            let startIdx = midIdx - window
            guard startIdx >= 0 else { continue }
            // The tail of the duplicate must lie entirely in the
            // streaming portion — we never rewrite sealed segments. If
            // the duplicate straddles back into segments, skip and let
            // a shorter window catch the in-streaming portion instead.
            guard midIdx >= segmentBoundary else { continue }

            let tail = Array(combinedNormalized[midIdx..<endIdx])
            let prev = Array(combinedNormalized[startIdx..<midIdx])
            if tail == prev {
                // Keep only the streaming prefix up to where the
                // duplicate's tail begins. May be empty (duplicate
                // started right at the boundary), which clears
                // streaming entirely. Reassemble from the ORIGINAL
                // tokens so we don't strip user-visible punctuation.
                let keepFromStreaming = combinedOriginal[segmentBoundary..<midIdx]
                streaming = keepFromStreaming.isEmpty
                    ? ""
                    : keepFromStreaming.joined(separator: " ")
                return
            }
        }

        // Fallback: full dedup check between streaming and the last
        // segment. Catches the OpenAI Realtime pause-pattern that the
        // adjacent-window scan above can't see — at a pause, the
        // server emits a fresh translation that lands in `streaming`
        // (no period yet → no flush → never reaches the segment
        // commit gate). The user sees segment + streaming side by
        // side and reads it as "doubled".
        //
        // We run the SAME five-layer dedup as the segment commit gate:
        // exact / prefix-of / suffix-of / contains-prev / LCS
        // partial-overlap. That way the streaming buffer is judged by
        // the same rules as if it were about to be committed — no
        // matter where the duplicate lives in the pipeline, the same
        // logic catches it.
        //
        // Important: this runs on every `append()` so as soon as the
        // streaming buffer crosses any threshold it gets cleared
        // immediately, not only when the next sentence terminator
        // arrives.
        if let last = segments.last {
            let streamNorm = TranscriptTextNormalizer.dedupKey(streaming)
            if !streamNorm.isEmpty,
               Self.wouldBeDroppedAsDuplicate(
                   candidateText: streaming,
                   candidateKey: streamNorm,
                   previousText: last.text
               )
            {
                streaming = ""
            }
        }
    }

    /// Per-token normalizer used by `collapseAdjacentRepetitions` for
    /// equality comparison. Strips outer punctuation and lowercases.
    /// Keep this minimal — heavy normalization (e.g. removing all
    /// punctuation, including embedded apostrophes in "don't") would
    /// produce false positives.
    ///
    /// `nonisolated` because the function is pure (no captured state,
    /// no globals) and we want to call it from any context — including
    /// the `.map` over the token array inside `collapseAdjacentRepetitions`,
    /// which under Swift 6 strict concurrency would otherwise complain
    /// about inferred main-actor isolation on the Self reference.
    private nonisolated static func normalizeForCollapse(_ word: String) -> String {
        return word
            .trimmingCharacters(in: .punctuationCharacters)
            .lowercased()
    }

    mutating func reset() {
        segments.removeAll(keepingCapacity: true)
        streaming.removeAll(keepingCapacity: true)
    }

    /// Force-finalize whatever is in `streaming` (used on stop or session save).
    mutating func sealStreaming() {
        Self.trace("sealStreaming START streaming-len=\(streaming.count) segments=\(segments.count) streaming=\"\(Self.preview(streaming))\"")
        // One last cross-boundary collapse pass before we commit. Catches
        // any duplicate that slipped past the per-delta collapse — e.g.
        // because the deltas arrived at the exact moment of stop and we
        // haven't yet had an append() call to re-evaluate.
        collapseAdjacentRepetitions()

        let trimmed = streaming.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            // Route through the centralized dedup gate so the seal path
            // gets the same prefix/suffix/contains protection as the
            // streaming flush path. Single source of truth for
            // "is this segment a duplicate?" — easier to reason about
            // than per-call-site inline checks.
            appendSegmentSkippingDuplicates(text: trimmed, language: currentSourceLanguage)
        }
        streaming.removeAll(keepingCapacity: true)
        capSize()
    }

    mutating func commitFinal(_ text: String) {
        let normalized = TranscriptTextNormalizer.normalize(text)
        guard !normalized.isEmpty else {
            streaming.removeAll(keepingCapacity: true)
            return
        }
        streaming.removeAll(keepingCapacity: true)
        appendSegmentSkippingDuplicates(text: normalized, language: currentSourceLanguage)
        capSize()
    }

    private mutating func flushFinishedSentences() {
        guard let lastTerminator = streaming.lastIndex(where: { Self.sentenceTerminators.contains($0) }) else {
            return
        }
        Self.trace("flushFinishedSentences terminator-found streaming-len=\(streaming.count) segments-before=\(segments.count) streaming=\"\(Self.preview(streaming))\"")
        // Don't commit the entire streaming buffer if we're mid-word.
        let endIndex = streaming.index(after: lastTerminator)
        let committedPart = String(streaming[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let remainder = String(streaming[endIndex...])
        guard !committedPart.isEmpty else { return }

        // Split the committed part on sentence boundaries so each sentence
        // becomes its own segment (cheaper to diff in SwiftUI).
        let lang = currentSourceLanguage
        var current = ""
        for character in committedPart {
            current.append(character)
            if Self.sentenceTerminators.contains(character) {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    appendSegmentSkippingDuplicates(text: trimmed, language: lang)
                }
                current.removeAll(keepingCapacity: true)
            }
        }

        let leftover = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leftover.isEmpty {
            appendSegmentSkippingDuplicates(text: leftover, language: lang)
        }
        streaming = TranscriptTextNormalizer.normalizeStreamingBuffer(remainder)
    }

    /// Segment-level dedup gate. Called from every commit path
    /// (`flushFinishedSentences` per-sentence loop, `capSize` force-commit,
    /// `sealStreaming` final). Reasons we need this layer in addition to
    /// the per-delta N-gram collapse:
    ///
    ///   * `flushFinishedSentences` runs *after* `collapseAdjacentRepetitions`
    ///     in `append()`, but there's a race window when a single SSE
    ///     chunk arrives carrying both the period that closes the
    ///     previous duplicate AND the start of the next — the collapse
    ///     can miss the match because the streaming buffer happens to
    ///     be in a transient state at that exact append.
    ///   * Llama on Groq has been observed to emit `"X. X."` within a
    ///     single response under temperature=0; if the period
    ///     boundaries hit our buffer cleanly, both halves flush to
    ///     segments before the cross-boundary N-gram window matches.
    ///
    /// Exact adjacent duplicates are always dropped. Fuzzy prefix/suffix
    /// matching is limited to longer segments so short natural repeats
    /// ("Yes." "Yes.") can still pass through when they are not byte-identical.
    private mutating func appendSegmentSkippingDuplicates(text: String, language: String?) {
        let normalizedText = TranscriptTextNormalizer.normalize(text)
        let trimmedNorm = TranscriptTextNormalizer.dedupKey(normalizedText)
        guard !trimmedNorm.isEmpty else {
            Self.trace("commit SKIP empty-key raw=\"\(Self.preview(text))\"")
            return
        }

        if let last = segments.last {
            let verdict = Self.dedupVerdict(
                candidateText: normalizedText,
                candidateKey: trimmedNorm,
                previousText: last.text
            )
            Self.trace(
                "commit verdict=\(verdict.reason) dropped=\(verdict.dropped) " +
                "cand=\"\(Self.preview(normalizedText))\" " +
                "last=\"\(Self.preview(last.text))\" " +
                "candKey=\"\(Self.preview(trimmedNorm, limit: 60))\" " +
                "lastKey=\"\(Self.preview(TranscriptTextNormalizer.dedupKey(last.text), limit: 60))\" " +
                "candHex=\(Self.hexDump(normalizedText)) " +
                "lastHex=\(Self.hexDump(last.text))"
            )
            if verdict.dropped { return }
        } else {
            Self.trace("commit APPEND first-segment \"\(Self.preview(normalizedText))\"")
        }
        segments.append(TranscriptSegment(text: normalizedText, sourceLanguage: language))
        Self.trace("commit APPENDED total-segments=\(segments.count) streaming-len=\(streaming.count)")
    }

    // MARK: - Diagnostic hook (instrumentation)

    /// Optional hook for routing internal trace events to the app's
    /// diagnostics store. Set from `TranslationViewModel` so we can
    /// see the exact sequence of segment commits, deltas, and dedup
    /// verdicts in the user's exported debug log. Nil by default —
    /// has no runtime cost when not wired up.
    nonisolated(unsafe) static var diagnosticHook: ((String) -> Void)?

    private static func trace(_ message: String) {
        diagnosticHook?(message)
    }

    /// Short ASCII-safe preview of a string for log lines. Truncates
    /// at `limit` and replaces newlines with the U+23CE return symbol
    /// so multi-line content fits one log row.
    private static func preview(_ text: String, limit: Int = 50) -> String {
        let collapsed = text.replacingOccurrences(of: "\n", with: "⏎")
        if collapsed.count <= limit { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    /// Unicode-codepoint preview of the FIRST ~25 chars of a string.
    /// Reveals invisible differences (curly vs straight apostrophe,
    /// NBSP vs regular space, etc.) that the dedupKey normalizer
    /// might be erasing only on one side of a comparison.
    private static func hexDump(_ text: String, limit: Int = 25) -> String {
        let scalars = Array(text.unicodeScalars.prefix(limit))
        return scalars
            .map { String(format: "%04X", $0.value) }
            .joined(separator: "·")
    }

    /// Single source of truth for "is this candidate text a duplicate
    /// of the previous one?" — used at every commit gate
    /// (`appendSegmentSkippingDuplicates`) AND inside the live
    /// streaming collapse (`collapseAdjacentRepetitions`) so the
    /// behavior is identical whether the duplicate sits in
    /// `streaming` or is about to be sealed as a segment.
    private static func wouldBeDroppedAsDuplicate(candidateText: String,
                                                  candidateKey: String,
                                                  previousText: String) -> Bool {
        return dedupVerdict(
            candidateText: candidateText,
            candidateKey: candidateKey,
            previousText: previousText
        ).dropped
    }

    /// Verdict of the five-layer dedup gate. Carries `reason` so the
    /// diagnostic hook can log WHICH check fired (or why nothing
    /// fired). This is what makes the post-mortem productive: instead
    /// of "duplicate slipped through", we see the exact reason string
    /// like "lcs-overlap" or "allowed" in the user's debug export.
    nonisolated static func dedupVerdict(candidateText: String,
                                         candidateKey: String,
                                         previousText: String) -> DedupVerdict {
        let previousKey = TranscriptTextNormalizer.dedupKey(previousText)
        if candidateKey.isEmpty || previousKey.isEmpty {
            return DedupVerdict(dropped: false, reason: "allowed-empty-key")
        }

        // 1. Exact normalized identity. Cheapest and catches the most
        //    common case: same sentence with different trailing
        //    punctuation, casing, or whitespace.
        if candidateKey == previousKey {
            return DedupVerdict(dropped: true, reason: "exact")
        }

        // 2-4. Affix-style matches. Only fire on substantive lengths
        //      so emphatic short repeats slip through.
        if candidateKey.count >= 8 {
            if previousKey.hasPrefix(candidateKey) {
                return DedupVerdict(dropped: true, reason: "prefix-of-last")
            }
            if previousKey.hasSuffix(candidateKey) {
                return DedupVerdict(dropped: true, reason: "suffix-of-last")
            }
            if candidateKey.hasPrefix(previousKey) || candidateKey.hasSuffix(previousKey) {
                return DedupVerdict(dropped: true, reason: "contains-prev")
            }
        }

        // 5. LCS partial-overlap. Catches the OpenAI Realtime
        //    turn-restart pattern where the new utterance has a fresh
        //    opener and then verbatim restates the previous body.
        if shouldDropAsPartialOverlap(
            candidateText: candidateText,
            previousText: previousText
        ) {
            return DedupVerdict(dropped: true, reason: "lcs-overlap")
        }

        return DedupVerdict(dropped: false, reason: "allowed")
    }

    /// Outcome of one dedup-gate evaluation. `reason` is a short tag
    /// for the diagnostic log.
    nonisolated struct DedupVerdict {
        let dropped: Bool
        let reason: String
    }

    /// Returns true if `candidateText` shares a long contiguous word
    /// sequence with `previousText`, suggesting it is a turn-restart
    /// repetition of the previous segment rather than a genuinely
    /// new utterance.
    ///
    /// Thresholds chosen to fire only on clear duplicates without
    /// blocking emphatic short repeats:
    ///   * Minimum candidate length: 5 normalized words. Empirical:
    ///     the OpenAI Realtime pause-restart pattern produces
    ///     duplicates as short as 7 words ("It's still there,
    ///     Smoky's gone, he's not."). Single-word "Yes." doubles
    ///     stay legitimate because they don't hit 5 words.
    ///   * Minimum shared run: 5 consecutive matching words.
    ///   * Minimum coverage: 60% of the candidate's words must be
    ///     inside the shared run. A few brand-new words at the start
    ///     still trip this if the remainder is verbatim.
    private nonisolated static func shouldDropAsPartialOverlap(candidateText: String,
                                                               previousText: String) -> Bool {
        let candidateWords = candidateText
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map { Self.normalizeForCollapse(String($0)) }
            .filter { !$0.isEmpty }
        guard candidateWords.count >= 5 else { return false }

        let previousWords = previousText
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map { Self.normalizeForCollapse(String($0)) }
            .filter { !$0.isEmpty }
        guard !previousWords.isEmpty else { return false }

        let sharedRun = longestCommonContiguousRun(candidateWords, previousWords)
        guard sharedRun >= 5 else { return false }

        let coverage = Double(sharedRun) / Double(candidateWords.count)
        return coverage >= 0.6
    }

    /// Classic O(n·m) longest-common-substring DP over arrays of
    /// equatable elements. Returns the length of the longest
    /// contiguous run that appears in both inputs. Uses two rolling
    /// rows to keep memory O(min(n, m)) instead of O(n·m). Performance
    /// is fine for our scale — both inputs are typically < 60 words
    /// (the segment lookback cap), so worst case is ~3600 comparisons.
    private nonisolated static func longestCommonContiguousRun<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        // Swap so b is the shorter one — keeps the rolling rows small.
        let (aArr, bArr) = a.count <= b.count ? (b, a) : (a, b)
        var prev = [Int](repeating: 0, count: bArr.count + 1)
        var curr = [Int](repeating: 0, count: bArr.count + 1)
        var best = 0
        for i in 1...aArr.count {
            for j in 1...bArr.count {
                if aArr[i - 1] == bArr[j - 1] {
                    curr[j] = prev[j - 1] + 1
                    if curr[j] > best { best = curr[j] }
                } else {
                    curr[j] = 0
                }
            }
            swap(&prev, &curr)
            // Reset the now-stale "curr" row for the next iteration.
            // (After swap, curr holds the previous-iteration values
            // that are no longer needed.)
            for k in 0..<curr.count { curr[k] = 0 }
        }
        return best
    }

    private mutating func capSize() {
        if streaming.count > Constants.Transcript.maxLiveCharactersBeforeCommit {
            // Streaming has grown too large without a sentence boundary; force
            // commit it so we don't keep one giant Text in memory.
            let trimmed = streaming.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                appendSegmentSkippingDuplicates(text: trimmed, language: currentSourceLanguage)
            }
            streaming.removeAll(keepingCapacity: true)
        }

        // Drop oldest segments past the in-memory limit (still saved to disk).
        if segments.count > Constants.Transcript.maxLiveSegments {
            let overflow = segments.count - Constants.Transcript.maxLiveSegments
            segments.removeFirst(overflow)
        }
    }
}

enum TranscriptRole: String {
    case input
    case output
}

/// Centralized realtime transcript state. It separates provider events into
/// delta, partial, and final phases so rendering is idempotent: replaying a
/// full partial replaces the visible partial instead of appending a duplicate,
/// and a final commit clears the matching partial before it is stored.
@MainActor
final class TranscriptCoordinator {
    private struct EventRecord {
        let key: String
        let timestamp: Date
    }

    private let dedupWindowSeconds: TimeInterval = 2.0
    private let maxEventRecords = 96
    private var recentEvents: [EventRecord] = []

    func reset() {
        recentEvents.removeAll(keepingCapacity: true)
    }

    func ingest(
        text: String,
        role: TranscriptRole,
        phase: TranscriptEventPhase,
        provider: RealtimeProviderID,
        sessionID: UUID,
        into transcript: inout LiveTranscript
    ) -> Bool {
        let normalized = TranscriptTextNormalizer.normalize(text)
        let payload = phase == .delta ? text : normalized
        guard phase == .delta ? !text.isEmpty : !normalized.isEmpty else { return false }

        let now = Date()
        pruneEvents(now: now)

        let eventKey = makeEventKey(
            text: phase == .delta ? text : normalized,
            role: role,
            phase: phase,
            provider: provider,
            sessionID: sessionID
        )
        if recentEvents.contains(where: { $0.key == eventKey }) {
            return false
        }
        recentEvents.append(EventRecord(key: eventKey, timestamp: now))
        if recentEvents.count > maxEventRecords {
            recentEvents.removeFirst(recentEvents.count - maxEventRecords)
        }

        let before = transcript.fullText
        let hadStreaming = !transcript.streaming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch phase {
        case .delta:
            transcript.append(payload)
        case .partial:
            if TranscriptTextNormalizer.equivalent(transcript.lastRenderedLine, normalized) {
                return false
            }
            transcript.replacePartial(normalized)
        case .final:
            if TranscriptTextNormalizer.equivalent(transcript.lastRenderedLine, normalized),
               transcript.streaming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
            transcript.commitFinal(normalized)
        }
        // A final event often moves the same visible text from the streaming
        // buffer into finalized segments. The rendered `fullText` can be
        // byte-identical before/after, but the transcript state did change:
        // the partial is no longer provisional and must be eligible for
        // persistence/session save.
        return before != transcript.fullText || (phase == .final && hadStreaming)
    }

    private func pruneEvents(now: Date) {
        recentEvents.removeAll { now.timeIntervalSince($0.timestamp) > dedupWindowSeconds }
    }

    private func makeEventKey(
        text: String,
        role: TranscriptRole,
        phase: TranscriptEventPhase,
        provider: RealtimeProviderID,
        sessionID: UUID
    ) -> String {
        let normalized = TranscriptTextNormalizer.dedupKey(text)
        // Delta streams can legitimately repeat very short tokens. For those,
        // rely on the append/rendering layer instead of an over-eager event
        // key that would eat common words.
        if phase == .delta && normalized.count < 12 {
            return "\(provider.rawValue)|\(sessionID.uuidString)|\(role.rawValue)|\(phase)|\(UUID().uuidString)"
        }
        return "\(provider.rawValue)|\(sessionID.uuidString)|\(role.rawValue)|\(phase)|\(normalized)"
    }
}

/// Pure text-transformation helpers. Marked `nonisolated` throughout
/// so they can be called from any actor context — the project's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` would otherwise pin
/// every member to MainActor, which collides with the LiveTranscript
/// dedup pipeline that runs from nonisolated static helpers.
nonisolated enum TranscriptTextNormalizer {
    static func normalizeStreamingDelta(_ text: String, isAtStart: Bool) -> String {
        var result = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)

        if isAtStart {
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return result
    }

    static func normalizeStreamingBuffer(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        result = result.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "\\s+([,.!?;:，。！？；：])",
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "([,.!?;:])([^\\s\\d,.!?;:])",
            with: "$1 $2",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "([A-Za-z])([0-9])",
            with: "$1 $2",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "([0-9])([A-Za-z])",
            with: "$1 $2",
            options: .regularExpression
        )

        return trimLeadingWhitespace(result)
    }

    static func normalize(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        result = result.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "\\s+([,.!?;:，。！？；：])",
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "([,.!?;:])([^\\s\\d,.!?;:])",
            with: "$1 $2",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "([A-Za-z])([0-9])",
            with: "$1 $2",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "([0-9])([A-Za-z])",
            with: "$1 $2",
            options: .regularExpression
        )

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func dedupKey(_ text: String) -> String {
        normalize(text)
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    static func equivalent(_ lhs: String?, _ rhs: String) -> Bool {
        guard let lhs else { return false }
        let left = dedupKey(lhs)
        let right = dedupKey(rhs)
        return !left.isEmpty && left == right
    }

    private static func trimLeadingWhitespace(_ text: String) -> String {
        var result = text
        while let first = result.first, first.isWhitespace {
            result.removeFirst()
        }
        return result
    }
}
