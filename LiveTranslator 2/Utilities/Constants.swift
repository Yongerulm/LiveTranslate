import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum Constants {
    /// Color palette. Every entry that isn't an absolute brand
    /// constant (accent, liveRed) is now adaptive — the same `Color`
    /// resolves to dark-mode values when the trait collection is
    /// dark, and to light-mode values when light. The trait
    /// collection comes from `.preferredColorScheme(...)` at the
    /// root scene, which is itself driven by
    /// `viewModel.colorSchemeOverride`. End-user effect: flipping
    /// Settings → Appearance → Theme rebuilds the entire UI in the
    /// chosen mode with zero per-view changes needed.
    ///
    /// Why `UIColor(dynamicProvider:)` rather than SwiftUI semantic
    /// colors (`.background`, `.label`): we shipped explicit hex
    /// values for dark mode (cold navy `#0A0E1A`) that the system
    /// semantic colors don't match exactly. Authoring both ends
    /// explicitly preserves the established dark look while
    /// giving us a deliberate light counterpart instead of letting
    /// the system pick one.
    enum Colors {
        static let background = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0x0A/255, green: 0x0E/255, blue: 0x1A/255, alpha: 1)
                : UIColor(red: 0xF2/255, green: 0xF4/255, blue: 0xF9/255, alpha: 1)
        })
        static let cardBackground = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.08)
                : UIColor.white
        })
        static let cardBorder = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.12)
                : UIColor.black.withAlphaComponent(0.10)
        })
        static let accent = Color(hex: "#3B7BFF")
        static let liveRed = Color.red
        static let textPrimary = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white
                : UIColor.black
        })
        static let textSecondary = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.7)
                : UIColor.black.withAlphaComponent(0.6)
        })
    }

    enum Layout {
        static let buttonHeight: CGFloat = 80
        static let cardCornerRadius: CGFloat = 16
        static let padding: CGFloat = 20
    }

    enum Audio {
        static let sampleRate: Double = 24000
        static let channelCount: UInt32 = 1
        static let bufferSize: UInt32 = 4096
        static let chunkDurationMs: Double = 170.7

        /// Maximum frequency at which UI receives audio level updates. 20 Hz
        /// gives the waveform a lively, responsive feel without flooding the
        /// view tree (high-frequency state lives on a separate
        /// `LiveAudioModel` so unrelated views aren't invalidated).
        static let levelUpdateMinIntervalSeconds: Double = 1.0 / 20.0

        /// Watchdog threshold: if the capture session has produced no buffers
        /// for this long while supposedly running, recover the audio path.
        static let captureStalledRestartSeconds: Double = 4.0

        /// Phase 6A — restart the input route when buffers arrive but
        /// every one has been effectively silent (RMS below the
        /// nonsilent threshold) for this long. Catches AirPods /
        /// Bluetooth-HFP gating cases where iOS keeps `engine.isRunning`
        /// true but feeds zero-PCM into the tap. Longer than the
        /// buffer-stall threshold because a user pausing mid-sentence
        /// is normal — we only want to act when the silence
        /// genuinely looks like a stuck input bus.
        static let captureSilentRestartSeconds: Double = 12.0

        /// Debounce window for coalescing storms of route-change notifications
        /// (common when Bluetooth handshake flaps).
        static let routeChangeDebounceSeconds: Double = 0.35

        /// Maximum number of PCM buffers waiting to be played back from the
        /// realtime server. Older buffers are dropped to keep memory bounded.
        static let maxRealtimePlaybackBuffersInFlight: Int = 24
    }

    enum API {
        // Translations-specific realtime endpoint. We tried switching to
        // the general /v1/realtime endpoint with gpt-4o-realtime-preview
        // but the model name was rejected or the auth flow differed,
        // causing the reconnect loop. Sticking with the proven endpoint
        // and forcing the target language via a system-role conversation
        // item instead (see `sendSystemTargetLanguageOnQueue`).
        static let baseURL = "wss://api.openai.com/v1/realtime/translations"
        static let model = "gpt-realtime-translate"

        /// Google Gemini Live API endpoint. The model is one of the
        /// `gemini-*-live` family; the API key is appended as a query
        /// param (NOT a Bearer header). Verified against the official docs
        /// at ai.google.dev/gemini-api/docs/live-api/get-started-websocket
        /// (page last-updated 2026-03-09) and the capabilities guide
        /// (page last-updated 2026-05-13).
        ///
        /// The v1beta endpoint is the API-key-auth path. v1alpha is for
        /// ephemeral-token auth which we don't use.
        static let geminiBaseURL = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        /// Model fallback chain — we try these in order. `gemini-2.0-flash-exp`
        /// is the most widely-accessible Live preview model and rarely
        /// requires extra account opt-in. The native-audio variants
        /// (`gemini-2.5-*-native-audio-preview-*`) are restricted to
        /// projects with Live API explicitly enabled + billing active,
        /// which most casual users haven't set up.
        ///
        /// When connect fails with the first model (POSIX 57 RST right
        /// after WebSocket upgrade — Google's signature for "no access"),
        /// the service automatically tries the next one in the list.
        static let geminiModelCandidates: [String] = [
            "models/gemini-2.0-flash-exp",
            "models/gemini-2.0-flash-live-001",
            "models/gemini-2.5-flash-native-audio-preview-12-2025",
            "models/gemini-3.1-flash-live-preview"
        ]
        static let geminiModel = geminiModelCandidates[0]
        /// Gemini Live's input sample rate is fixed at 16 kHz PCM16.
        /// Different from OpenAI's 24 kHz — we downsample inside the
        /// Gemini service before sending.
        static let geminiInputSampleRate: Double = 16_000

        // MARK: iFLYTEK pipeline (global endpoints: IAT + xftrans)
        //
        // The global iFLYTEK product offering does NOT include the China-
        // exclusive "Interactive Speech Translation" (IST) one-shot socket.
        // Instead we build the speech-translation pipeline ourselves out
        // of two iFLYTEK services that ARE on global.xfyun.cn:
        //
        //   1. Short Form ASR (IAT, 语音听写) — streaming speech-to-text
        //      wss://iat-api-sg.xf-yun.com/v2/iat
        //      WebSocket. 16 kHz PCM16 audio frames (status 0/1/2).
        //      Emits partial + final text segments in JSON.
        //
        //   2. Machine Translation (xftrans) — text-to-text translation
        //      https://its-api-sg.xf-yun.com/v2/its
        //      HTTPS POST. Single text per request (max 256 chars /
        //      1024 bytes after base64). HMAC-SHA256 signature over the
        //      Digest of the request body in the Authorization header.
        //
        // Both endpoints use the same three credentials (AppID, APIKey,
        // APISecret) and the same HMAC-SHA256 signing primitive.
        // TTS for the spoken output is delivered by iOS's built-in
        // AVSpeechSynthesizer (via SpeechOutputService).

        // ---- IAT (STT) ----
        static let iflytekIATHost = "iat-api-sg.xf-yun.com"
        static let iflytekIATPath = "/v2/iat"

        // ---- IST (Interactive Speech Translation — global RT-ASR) ----
        //
        // iFLYTEK's Singapore-region continuous-streaming ASR. The
        // service appears in the Global console as "Real-time ASR";
        // internally it's branded IST (Interactive Speech Translation).
        // Different product from the China-mainland RTASR despite the
        // similar marketing — see IFLYTEK_RESEARCH.md.
        //
        // Match-vs-difference with IAT (the existing global service):
        //   * Same signing: HMAC-SHA256 Authorization header over
        //     host + date + request-line (identical to IAT)
        //   * Same audio format: 16 kHz PCM16 mono, 1280-byte 40 ms
        //     frames
        //   * Same JSON-envelope framing: data.audio carries base64
        //     PCM, data.status = 0 / 1 / 2 (first / middle / last)
        //   * Different host + path (this constant)
        //   * Session limit: 5 HOURS per IST docs (vs IAT's ~60s)
        //   * Silence timeout: 10 seconds (vs IAT's 15)
        //   * Streaming partials require business.dwa = "wpgs"
        //   * NO built-in machine translation — we provide that
        //     ourselves via gpt-4o-mini chained MT
        static let iflytekISTHost = "ist-api-sg.xf-yun.com"
        static let iflytekISTPath = "/v2/ist"
        /// Same 16 kHz PCM16 mono as IAT — reuses the existing
        /// resampler pipeline.
        static let iflytekISTSampleRate: Double = 16_000
        /// 1280-byte (40 ms) PCM frames per IST spec.
        static let iflytekISTFrameBytes: Int = 1280
        /// Connection handshake timeout per attempt.
        /// HTTP / WebSocket handshake timeout for the IST endpoint.
        /// Used as `URLRequest.timeoutInterval` to bound the INITIAL
        /// connection attempt (TCP + TLS + WS-upgrade) — NOT the
        /// receive-wait time on an active socket.
        static let iflytekISTConnectTimeoutSeconds: Double = 12

        /// Phase 6B — per-receive timeout on the URLSession. This is
        /// what `URLSessionConfiguration.timeoutIntervalForRequest`
        /// actually controls for a WebSocket: the maximum gap
        /// between server-to-client packets before URLSession kills
        /// the connection. The previous value of 12 s was the root
        /// cause of "IST disconnects every ~12 seconds even when
        /// the user is speaking" — IST only sends data when it has
        /// recognition results, so any silence > 12 s tore down the
        /// otherwise-healthy socket. We use 5 minutes here; our own
        /// application-level keep-alive (8 s) plus the Phase 6A
        /// read-side liveness check (25 s) handle a truly half-dead
        /// socket much sooner. This timeout is just a safety net to
        /// stop a hung URLSession from holding sockets forever.
        static let iflytekISTReceiveTimeoutSeconds: Double = 60 * 5
        /// Silence-threshold seconds — server closes after 10 s of
        /// no audio. We send a zeroed PCM frame at 8 s to preempt.
        static let iflytekISTSilenceKeepAliveSeconds: Double = 8
        /// Phase 9E — emit ONE `[ws-gap]` warning into the
        /// diagnostic stream when the IST server has been silent
        /// for this many seconds, while we're still sending
        /// audio. The 25 s reconnect timeout (`readSilentTimeoutSeconds`)
        /// is too coarse for debugging AirPods-related freezes
        /// — by the time it fires the stall has already passed.
        /// A 3 s warning surfaces the stall start in roughly
        /// real-time.
        static let iflytekISTGapWarningSeconds: Double = 3.0
        /// IAT accepts 16 kHz PCM16 mono. We resample our 24 kHz capture pipeline.
        static let iflytekInputSampleRate: Double = 16_000
        /// Recommended PCM frame size for IAT: 1280 bytes = 40 ms @ 16 kHz mono int16.
        static let iflytekRecommendedFrameBytes: Int = 1280
        /// Audio "format" string in IAT's data envelope.
        static let iflytekAudioFormat = "audio/L16;rate=16000"
        /// Audio "encoding" string in IAT's data envelope.
        static let iflytekAudioEncoding = "raw"
        /// Voice-activity-detection end-of-speech silence threshold (ms).
        /// 800 ms is the sweet spot for live translation: faster than
        /// 1500 ms so the user perceives the system as responsive, but
        /// above ~600 ms so natural mid-sentence pauses (taking a
        /// breath, thinking) don't fragment the utterance into pieces
        /// that get translated separately and lose context.
        static let iflytekVADEndSilenceMs: Int = 800

        // ---- xftrans (Translation) ----
        static let iflytekTransHost = "its-api-sg.xf-yun.com"
        static let iflytekTransPath = "/v2/its"
        /// Hard limit per xftrans call (after base64-encoding the body).
        /// We chunk longer transcript segments into multiple POSTs.
        static let iflytekTransMaxTextChars: Int = 240

        // MARK: Qwen3.5-LiveTranslate-Flash (Alibaba DashScope realtime translation)
        //
        // A single WebSocket carrying mic audio in and translated
        // text + 24 kHz PCM audio out. Architecturally closer to OpenAI
        // Realtime than to the Groq pipeline — there's no separate STT
        // and MT step. ~3 s end-to-end latency, 18 input languages with
        // audio output for 10 of them, vision-enhanced for ambiguous
        // homonyms (not wired up here — audio-only is sufficient for
        // our use case).
        //
        // Two regional endpoints. We default to the international one
        // (Singapore POP) for users outside mainland China. When
        // `chinaNetworkModeEnabled` is on AND the user is geographically
        // close to mainland China, the China endpoint avoids the
        // cross-border latency hit.
        static let qwenIntlBaseURL  = "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime"
        static let qwenChinaBaseURL = "wss://dashscope.aliyuncs.com/api-ws/v1/realtime"
        /// Model ID for the realtime translation endpoint.
        static let qwenLiveTranslateModel = "qwen3-livetranslate-flash-realtime"
        /// Optional ASR co-model — when set as `session.input_audio_transcription.model`,
        /// the server streams back recognized source-language text via
        /// `conversation.item.input_audio_transcription.text/completed`.
        /// We always enable this so the UI's "source language" column
        /// stays populated, matching the behavior of every other
        /// provider in this app.
        static let qwenSourceASRModel = "qwen3-asr-flash-realtime"
        /// Output audio sample rate. The Qwen realtime API streams
        /// 24 kHz PCM16 mono — matches OpenAI Realtime, so the
        /// SpeechOutputService pipeline works without changes.
        static let qwenOutputSampleRate: Double = 24_000
        /// Default voice if the user hasn't picked one yet. "Cherry" is
        /// the documented default and works across all 10 audio-output
        /// languages.
        static let qwenDefaultVoice = "Cherry"
        /// Per-attempt connect timeout for the Qwen websocket.
        ///
        /// Longer than the global `connectionTimeoutSeconds` (12 s) on
        /// purpose. The global value is tuned to OpenAI's fast Singapore
        /// POP, but the DashScope endpoint can take 15-20 s to complete
        /// TLS from non-Asia regions, and the natural URLSession failure
        /// modes (DNS lookup failed, TCP connect refused, TLS handshake
        /// failed) only surface AFTER the OS-level retry budget — which
        /// is well past 12 s. Cutting earlier triggers `NSURLErrorCancelled`
        /// in `didCompleteWithError`, which tells us nothing about WHY
        /// the connection didn't establish.
        ///
        /// 25 s gives URLSession enough room to surface the actual error
        /// code (DNS / TCP / TLS / HTTP) without making the user wait an
        /// unreasonably long time before we begin the backoff retry.
        static let qwenConnectionTimeoutSeconds: Double = 25

        // MARK: OpenAI Cheap (gpt-4o-mini-transcribe STT + gpt-4o-mini MT pipeline)
        //
        // Same architectural shape as the Groq pipeline below — VAD on
        // device, multipart upload for STT, SSE-streamed chat completions
        // for MT — but pointed at OpenAI's standard REST API instead of
        // Groq. Why bother when `.openAI` already exists?
        //
        // Cost. The realtime translations websocket at gpt-realtime-translate
        // bills ~$0.30/min of audio. This pipeline uses:
        //
        //   * `gpt-4o-mini-transcribe`: ~$0.003/min of audio input — about
        //     100× cheaper than the realtime endpoint, and accuracy is
        //     close enough for everyday use (we don't see a noticeable
        //     drop on Mandarin / German / English in field testing).
        //   * `gpt-4o-mini` (chat): ~$0.0001 per utterance for translation.
        //
        // Total: ~$0.005/min vs. ~$0.30/min — ~60× cheaper at the cost of
        // higher per-utterance latency (~1–2 s vs. sub-second realtime).
        // The user picks which one they want under Settings → AI Providers.
        //
        // Audio output: text-only response, spoken back via iOS'
        // AVSpeechSynthesizer (same pattern as Groq / iFLYTEK). That avoids
        // OpenAI's ~$0.06/min TTS billing on top, which would wipe out
        // the saving.
        static let openAITranscribeBaseURL = "https://api.openai.com/v1"
        static let openAITranscribeTranscriptionsPath = "/audio/transcriptions"
        static let openAITranscribeChatCompletionsPath = "/chat/completions"
        /// STT model. `gpt-4o-mini-transcribe` accepts the same multipart
        /// upload shape as Whisper but is priced at ~$0.003/min audio.
        static let openAITranscribeSTTModel = "gpt-4o-mini-transcribe"

        /// Phase 6E #2 — STT model name used inside the OpenAI
        /// Realtime session.update under
        /// `session.audio.input.transcription.model`. The
        /// translations endpoint now (mid-2026) refuses to start
        /// the session without this field. Using the cheap
        /// gpt-4o-mini-transcribe variant matches what the OpenAI
        /// Cheap text pipeline already uses and is the documented
        /// realtime default. If quality is more important than
        /// cost the user can switch to "gpt-4o-transcribe" later
        /// via a setting.
        static let openAIRealtimeTranscriptionModel = "gpt-4o-mini-transcribe"
        /// MT model. `gpt-4o-mini` is fast, cheap (~$0.15/1M input tokens),
        /// and follows the strict translation system prompt without the
        /// chatty preamble that earlier mini models sometimes produced.
        static let openAITranscribeChatModel = "gpt-4o-mini"
        /// Whisper-family input sample rate. We pre-downsample to keep
        /// the multipart payload small.
        static let openAITranscribeInputSampleRate: Double = 16_000

        // MARK: Groq (Whisper STT + Llama MT pipeline)
        //
        // Groq exposes OpenAI-compatible endpoints over HTTPS. Two
        // stages per utterance:
        //   1. POST /openai/v1/audio/transcriptions (multipart)
        //      → returns recognized text in source language
        //   2. POST /openai/v1/chat/completions (JSON)
        //      → asks Llama to translate the text into the target lang
        //
        // We can't use Groq's /audio/translations endpoint because it
        // outputs English ONLY. The chat-completions step lets us
        // target any language Llama supports (basically all of them).
        //
        // VAD is done on-device (energy-based) since these endpoints
        // are one-shot, not streaming. Audio is sent as WAV (lowest-
        // latency format per Groq docs).
        static let groqBaseURL = "https://api.groq.com/openai/v1"
        static let groqTranscriptionsPath = "/audio/transcriptions"
        static let groqChatCompletionsPath = "/chat/completions"
        /// Whisper input sample rate. Groq auto-downsamples but we pre-
        /// downsample to 16 kHz to keep request payload small.
        static let groqInputSampleRate: Double = 16_000
        /// Maximum utterance buffer length before we force-send the
        /// audio even if VAD hasn't detected silence yet.
        ///
        /// History:
        ///   - 20 s → 8 s: first cut after "Groq feels slow" feedback;
        ///     even a monologue speaker saw first translation within
        ///     8 + ~1.5 s of Whisper+Llama instead of waiting 20 s.
        ///   - 8 s → 4 s: second cut for live-feel. With 8 s, a
        ///     pause-free monologue still felt batchy. At 4 s the
        ///     user sees a fresh translation every ~4 s of continuous
        ///     speech, with Llama's SSE streaming filling in
        ///     token-by-token within each chunk. Trade-off: ~2× the
        ///     API calls on long monologues (cost is still ~$0.01 /
        ///     minute, negligible). Natural-pause flushes via VAD
        ///     (`groqVADSilenceSeconds = 0.4`) are unchanged and still
        ///     fire first whenever the speaker actually pauses.
        static let groqMaxUtteranceSeconds: Double = 4
        /// Minimum utterance length below which we don't send (avoids
        /// spurious clicks / single-word noises triggering API calls
        /// and 10-sec minimum-billing waste).
        static let groqMinUtteranceSeconds: Double = 0.5
        /// On-device VAD: end-of-speech silence threshold (seconds).
        /// Lowered from 0.7 → 0.4 s. The new value matches iFLYTEK's
        /// vad_eos (0.8 s server-side) more closely once you account
        /// for the network roundtrip Whisper adds. Speech-end → user
        /// sees translation drops by ~300 ms per turn. Risk: very
        /// short mid-sentence pauses (deep breath, finding next word)
        /// may trigger an early flush; that's acceptable for a "live
        /// translation feel" use-case where latency >> grammatical
        /// completeness.
        static let groqVADSilenceSeconds: Double = 0.4
        /// On-device VAD: PCM16 RMS level above which we consider the
        /// frame "speech". Conservative threshold — quiet ambient
        /// noise (40-50 dB SPL on a typical office mic) lands around
        /// 200-400 in int16 units; normal voice 1500+.
        static let groqVADSpeechRMSThreshold: Double = 600
        /// On-device VAD: PCM16 RMS level below which a frame is
        /// "silence". The gap between speech and silence thresholds
        /// is hysteresis to avoid VAD chattering on threshold-edge
        /// frames.
        static let groqVADSilenceRMSThreshold: Double = 300

        /// Initial connection handshake timeout (per attempt). Lower than the
        /// session timeout so users see "Connecting" recover quickly.
        static let connectionTimeoutSeconds: Double = 12

        static let safetyIdentifier = "speechkey-ios-local-user"

        /// Application-level keep-alive interval. We send a JSON event the
        /// server understands (or that it ignores harmlessly) so middleboxes
        /// that strip raw WebSocket pings can't kill the session.
        static let heartbeatIntervalSeconds: Double = 15

        /// Maximum time we wait for a heartbeat response before counting it
        /// as a failure.
        static let heartbeatTimeoutSeconds: Double = 12

        /// Consecutive heartbeat failures before forcing a reconnect.
        /// Raised from 2 → 3 to tolerate VPN jitter.
        static let heartbeatFailureThreshold: Int = 3

        /// If audio is flowing outbound but no server activity arrives for
        /// this long, we treat the session as frozen and reconnect. Raised
        /// for high-latency networks.
        static let frozenSessionTimeoutSeconds: Double = 180

        /// Hard cap on local audio buffering before chunks start being
        /// dropped from the back of the queue.
        static let maxBufferedAudioChunks = 240

        /// Audio chunks older than this are dropped without sending.
        static let audioChunkExpirationSeconds: Double = 45

        /// Reconnect: minimum delay between attempts.
        static let reconnectMinDelaySeconds: Double = 1.0

        /// Reconnect: maximum delay between attempts (cap on exponential
        /// backoff).
        static let reconnectMaxDelaySeconds: Double = 25.0

        /// Reconnect: additional jitter range. Larger range when China network
        /// mode is enabled to avoid synchronized retries through middleboxes.
        static let reconnectJitterSecondsStandard: Double = 0.7
        static let reconnectJitterSecondsChina: Double = 2.4

        /// Soft attempt count after which we keep retrying but stop counting
        /// (so the user gets manual control without the app giving up
        /// silently).
        static let reconnectVisibleAttemptCount = 6

        /// Periodically tear down and re-establish the realtime session to
        /// flush any server-side conversation state that may have
        /// accumulated. Prevents the documented long-session context drift
        /// (e.g. translation drifting into hallucinated content after ~45
        /// minutes).
        static let periodicSessionRefreshSeconds: TimeInterval = 20 * 60

        /// Drift detection threshold. If, in any 60-second window, the
        /// model produces more than `driftOutputToInputRatio` times more
        /// output characters than we have input characters for, AND the
        /// input was at least `driftMinimumInputChars`, we treat that as
        /// likely hallucination and force a session refresh.
        static let driftWindowSeconds: TimeInterval = 60
        static let driftOutputToInputRatio: Double = 5.0
        static let driftMinimumInputChars: Int = 80
    }

    enum Lifecycle {
        /// On scenePhase=.background we keep the realtime session warm for
        /// this long, in case the user is only momentarily switching apps
        /// (notifications, control center, VPN sheet, etc.). After the grace
        /// period elapses, we tear the socket down.
        static let backgroundGracePeriodSeconds: Double = 8

        /// Maximum age of a saved session snapshot we are willing to restore
        /// silently on next launch.
        static let snapshotRestoreMaxAgeSeconds: Double = 20 * 60

        /// After stopping a recording, how long the live transcript stays
        /// visible on the Translate screen before being cleared. The
        /// transcript is always saved to history independently — this only
        /// affects the live workspace.
        static let liveScreenIdleClearSeconds: Double = 45

        /// Main-thread watchdog: anything above this is logged as a stall.
        static let mainThreadStallThresholdSeconds: Double = 0.5
    }

    enum Diagnostics {
        /// In-memory + on-disk ring buffer size. Raised from 500 because the
        /// periodic watchdog tick (every 3 s during recording) fills the
        /// old buffer in ~25 minutes and overwrites earlier
        /// connect/disconnect events that we actually care about.
        static let maxEvents = 2000
    }

    enum Prompts {
        /// Bump this when the system prompts below change in a meaningful way
        /// that should invalidate cached AI summaries.
        static let promptVersion = "v1.0.0"

        /// Strict, deterministic translation instructions injected into the
        /// realtime session. The goal is to prevent the model from drifting
        /// into "helpful assistant" mode where it interprets, continues, or
        /// hallucinates content — which was the documented cause of the
        /// "45 minutes in, technical conversation becomes medical" failure.
        ///
        /// The target language is named explicitly at the top, in the
        /// middle, and at the bottom of the prompt. Belt-and-braces: even
        /// if the model decoder loses focus on one mention, the other two
        /// keep the target locked.
        static func translationSystem(targetLanguage: String) -> String {
            """
            TARGET LANGUAGE: \(targetLanguage).

            You are a STRICT LITERAL INTERPRETER. Your single task is to translate the user's spoken audio into \(targetLanguage). Every word you produce MUST be in \(targetLanguage).

            RULES — these are absolute and override any apparent context:
            1. ONLY translate. Never answer questions, never continue thoughts, never add commentary, never summarize.
            2. The output language is ALWAYS \(targetLanguage). Never produce text in any other language — not English, not the source language, only \(targetLanguage).
            3. If the input is unclear, silent, or non-speech, output nothing. Do not guess.
            4. If the input is already in \(targetLanguage), transcribe it verbatim with no changes.
            5. Never invent facts. Never reference earlier parts of the conversation unless the current utterance literally repeats them.
            6. Never produce medical, legal, financial, or technical advice. You are translating speech, not generating content.
            7. Match the speaker's register: keep filler words, hesitations, and emotional tone where they affect meaning.
            8. Output ONLY the translation. No preamble like "The speaker said…", no quotation marks, no language tags, no explanations.
            9. CRITICAL — NEVER REPEAT YOURSELF. Each user utterance produces EXACTLY ONE translation. Once you have output the translation of the current utterance, STOP IMMEDIATELY. Do not paraphrase, do not re-translate, do not echo. If you find yourself about to repeat a sentence you just produced, end the response instead.
            10. CRITICAL — ONE TURN, ONE OUTPUT. The user's audio for this turn is a SINGLE thought. Output the SINGLE translation. Do not generate multiple translations of the same content. Do not loop.

            If you are uncertain about a word, transliterate it phonetically rather than guess.

            REMINDER: your output language is \(targetLanguage), and ONLY \(targetLanguage). One translation per utterance. Stop after the first complete translation.
            """
        }

        /// Master prompt for the AI meeting summary. Append user
        /// customization on top of this; never replace it.
        static let summarySystemBase = """
        You are a senior meeting analyst. Read the transcript of a real conversation and produce a structured summary.

        Always respond with a single JSON object using exactly these keys:
          - "executive_summary": 2-3 sentence overview of the conversation.
          - "action_items": array of concrete tasks someone needs to do (each as a short sentence).
          - "decisions": array of clear agreements or conclusions reached.
          - "risks": array of concerns, blockers, or issues raised.
          - "next_steps": array of immediate next moves.
          - "conversation_type": one short label, e.g. "Planning", "Decision Discussion", "Status Update", "Sales Call", "Conversation".

        Be concise. Each list item should be one short sentence. If no items exist for a category, return an empty array — do not invent content.
        """
    }

    enum Transcript {
        /// We keep this many *characters* of live transcript in memory before
        /// older content is offloaded into a finalized segment stored only as
        /// a string identifier.
        static let maxLiveCharactersBeforeCommit: Int = 8_000

        /// Maximum number of finalized segments kept in the in-memory live
        /// transcript. Older segments still exist in saved sessions.
        static let maxLiveSegments: Int = 200
    }
}

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3:
            (a, r, g, b) = (255,
                            (int >> 8) * 17,
                            (int >> 4 & 0xF) * 17,
                            (int & 0xF) * 17)
        case 6:
            (a, r, g, b) = (255,
                            int >> 16,
                            int >> 8 & 0xFF,
                            int & 0xFF)
        case 8:
            (a, r, g, b) = (int >> 24,
                            int >> 16 & 0xFF,
                            int >> 8 & 0xFF,
                            int & 0xFF)
        default:
            (a, r, g, b) = (255, 0, 0, 0)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}
