import Foundation
import Combine
import SwiftUI

#if os(iOS)
import UIKit
#endif

// MARK: - MainThreadStallWatchdog

/// Background-thread probe that detects main-thread hangs.
///
/// Every 1 second a background timer captures the current time, then
/// dispatches a trivial block to the main queue. The block measures how
/// long it took to actually run. If the round-trip exceeds the threshold,
/// we know the main thread was blocked for that long. The event flows out
/// via a Combine subject — using a subject instead of a closure callback
/// avoids the Swift 6 "captured var 'self' in concurrently-executing
/// code" warning that arises when nesting `Task { @MainActor in ... }`
/// inside a `@Sendable` callback closure.
final class MainThreadStallWatchdog {
    let stallSubject = PassthroughSubject<TimeInterval, Never>()

    private let queue = DispatchQueue(label: "com.speechkey.mainthread.watchdog", qos: .utility)
    private var timer: DispatchSourceTimer?

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 1)
        t.setEventHandler { [weak self] in
            self?.probe()
        }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func probe() {
        let startedAt = Date()
        let subject = stallSubject
        DispatchQueue.main.async {
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed > Constants.Lifecycle.mainThreadStallThresholdSeconds {
                subject.send(elapsed)
            }
        }
    }
}

// MARK: - LiveAudioModel
//
// Defined here (rather than in its own file) so that no Xcode target
// configuration is needed — Xcode tracks source files via the .pbxproj and
// won't pick up new files on disk automatically.

/// Small `@MainActor` `ObservableObject` that holds the high-frequency state
/// the recording HUD needs (audio levels, activity state).
///
/// We keep this separate from `TranslationViewModel` on purpose: every push to
/// `audioLevels` invalidates the SwiftUI graph for whatever observes the
/// object, so isolating it here means the heavy Settings/History/Transcript
/// views — which only observe `TranslationViewModel` — don't get re-rendered
/// 10+ times a second while recording.
@MainActor
final class LiveAudioModel: ObservableObject {
    @Published var audioLevels: [Float] = [0, 0, 0, 0, 0]
    @Published var audioActivityState: AudioActivityState = .inactive

    /// Hysteresis: once we transition into `.audioDetected`, stay there for
    /// at least this long before allowing a transition back to `.noAudio`.
    private let detectedStickTime: TimeInterval = 0.25
    private var lastDetectionAt: Date = .distantPast

    /// Asymmetric thresholds: it takes a louder signal to *enter* the
    /// detected state than to *stay* in it. Standard noise-gate pattern.
    private let detectThreshold: Float = 0.07
    private let releaseThreshold: Float = 0.03

    /// Adaptive amplifier. We track a slowly-decaying running peak across
    /// the last several seconds and rescale incoming level arrays against
    /// it. A user who speaks very quietly will still see a dynamic
    /// waveform — the bars move when the user moves, not just when they're
    /// loud. A user yelling won't peg the bars flat at maximum either.
    private var recentPeak: Float = 0.3
    private let peakDecayPerSecond: Float = 0.6
    private let peakAttackFactor: Float = 1.2
    private let peakFloor: Float = 0.15
    private var lastUpdateAt: Date = .distantPast

    func reset() {
        audioLevels = [0, 0, 0, 0, 0]
        audioActivityState = .inactive
        lastDetectionAt = .distantPast
        recentPeak = 0.3
        lastUpdateAt = .distantPast
    }

    func updateLevels(_ levels: [Float], whileRecording: Bool) {
        let now = Date()

        // ----- Adaptive scaling -----
        let rawMax = levels.max() ?? 0
        if lastUpdateAt != .distantPast {
            let dt = Float(min(now.timeIntervalSince(lastUpdateAt), 0.5))
            // Decay the peak towards a soft floor.
            recentPeak = max(peakFloor, recentPeak - peakDecayPerSecond * dt)
        }
        if rawMax * peakAttackFactor > recentPeak {
            recentPeak = rawMax * peakAttackFactor
        }
        lastUpdateAt = now

        let scaler = max(peakFloor, recentPeak)
        let scaledLevels = levels.map { min(1.0, $0 / scaler) }
        audioLevels = scaledLevels

        guard whileRecording else {
            if audioActivityState != .inactive {
                audioActivityState = .inactive
            }
            return
        }

        let average = levels.reduce(0, +) / Float(max(levels.count, 1))
        let next: AudioActivityState

        switch audioActivityState {
        case .audioDetected:
            if average > releaseThreshold {
                lastDetectionAt = now
                next = .audioDetected
            } else if now.timeIntervalSince(lastDetectionAt) < detectedStickTime {
                next = .audioDetected
            } else {
                next = .noAudio
            }
        default:
            if average > detectThreshold {
                lastDetectionAt = now
                next = .audioDetected
            } else {
                next = .noAudio
            }
        }

        if next != audioActivityState {
            audioActivityState = next
        }
    }

    func markMicrophoneActive() {
        audioActivityState = .microphoneActive
        lastDetectionAt = .distantPast
    }
}

/// Coordinates audio capture, the realtime translation service, transcript
/// state, and persistence.
///
/// Threading: this object is `@MainActor`-isolated. The realtime service
/// dispatches its delegate callbacks to the main queue on our behalf, so we
/// don't need to hop manually inside delegate methods. Combine sinks that
/// originate on background queues use `.receive(on:)` to land here on main.
///
/// Important: the transcript state (`liveTranscript`) is the **single source
/// of truth** for what's currently being translated. We no longer maintain
/// `pendingX` / `xText` shadow strings updated on a 30 Hz timer — the live
/// transcript is mutated directly from the delegate, and SwiftUI coalesces
/// invalidations naturally per run-loop tick.
@MainActor
final class TranslationViewModel: ObservableObject {
    // MARK: - Published state

    @Published var recordingState: RecordingState = .idle {
        didSet {
            updateIdleTimer()
            pushWatchSnapshotIfNeeded()
        }
    }
    @Published var apiConnectionState: APIConnectionState = .idle {
        didSet {
            // Connection state drives the colour-dot + status string
            // on the watch face. Cheap to push (the service dedupes
            // identical payloads).
            pushWatchSnapshotIfNeeded()
        }
    }
    @Published var liveTranscript = LiveTranscript()
    @Published var pinyinText: String = ""
    @Published var errorMessage: String? = nil
    @Published var isConnected: Bool = false
    /// True when the *currently active provider* has an API key stored.
    /// Re-evaluates on provider switches and on save/remove via the
    /// `keychainKeyChangeCounter` trigger.
    @Published private(set) var isAPIKeyConfigured = false
    /// Bumped whenever a key save/remove for any provider happens, so we
    /// can re-derive `isAPIKeyConfigured`.
    @Published private(set) var keychainKeyChangeCounter: Int = 0
    @Published private(set) var translationActivityState: TranslationActivityState = .idle
    @Published private(set) var savedSessions: [ConversationSession] = []
    @Published var selectedOutputLanguageID: String {
        didSet {
            guard oldValue != selectedOutputLanguageID else { return }
            applyOutputLanguageChange()
        }
    }

    /// Currently selected source (input) language. iFLYTEK IAT cannot
    /// auto-detect, so the user picks explicitly. OpenAI/Gemini ignore
    /// this and rely on their own auto-detection. Defaults to English
    /// (matches the old hard-coded behavior so existing users see no
    /// change in default).
    @Published var selectedSourceLanguageID: String {
        didSet {
            guard oldValue != selectedSourceLanguageID else { return }
            UserDefaults.standard.set(selectedSourceLanguageID, forKey: Self.sourceLanguageKey)
            applySourceLanguageChange()
        }
    }

    /// Speed-vs-quality preset for the Groq provider. "Fast" uses
    /// whisper-large-v3-turbo + Llama 8B; "Quality" uses whisper-
    /// large-v3 + Llama 70B. Defaults to .fast since this is a live-
    /// translation app where latency matters more than perfect MT.
    @Published var groqQualityMode: GroqQualityMode {
        didSet {
            guard oldValue != groqQualityMode else { return }
            UserDefaults.standard.set(groqQualityMode.rawValue, forKey: Self.groqQualityModeKey)
            groqRealtimeService.setQualityMode(groqQualityMode)
        }
    }
    /// How translated text is played back to the user. See `SpeechOutputMode`
    /// for the trade-offs between off / on-device TTS / server-streamed audio.
    /// Persisted under `speechOutputModeKey`. Setting this routes the change
    /// straight through to `SpeechOutputService`, which tears down any
    /// in-flight playback so we never mix modes mid-session.
    @Published var speechOutputMode: SpeechOutputMode {
        didSet {
            guard oldValue != speechOutputMode else { return }
            UserDefaults.standard.set(speechOutputMode.rawValue, forKey: Self.speechOutputModeKey)
            speechOutputService.mode = speechOutputMode
            // Cost knob: tell the OpenAI realtime translations endpoint
            // whether we want it to keep generating audio output. When
            // the user is in iOS-Voice or Off mode we were paying
            // ~$0.24/min to have audio bytes generated server-side
            // that we then discarded client-side. This propagates the
            // wish down to the service, which sends a modality-hint
            // session.update.
            englishRealtimeService.setWantServerAudioOutput(speechOutputMode.wantsProviderNativeAudio)
        }
    }
    /// Global "play translation audio?" switch. Replaced the legacy
    /// four-way SpeechOutputMode picker — that knob conflated two
    /// independent questions ("audio yes/no" and "which voice"). This
    /// is the YES/NO half; the voice choice is per-provider via
    /// `providerVoicePreferences`. Setting this triggers
    /// `recomputeEffectiveSpeechOutputMode` which produces the actual
    /// runtime SpeechOutputMode value the audio service consumes.
    @Published var isAudioEnabled: Bool {
        didSet {
            guard oldValue != isAudioEnabled else { return }
            UserDefaults.standard.set(isAudioEnabled, forKey: Self.isAudioEnabledKey)
            recomputeEffectiveSpeechOutputMode()
        }
    }
    /// Per-provider voice preference. Keyed by `RealtimeProviderID.rawValue`
    /// so each text-only provider remembers its own iOS-vs-ElevenLabs
    /// choice independently. Native-audio providers (OpenAI Realtime,
    /// Qwen, Gemini) ignore their preference at runtime — their entry
    /// can sit in the dict but doesn't drive playback. Persisted as a
    /// JSON-encoded dict.
    @Published var providerVoicePreferences: [String: VoicePreference] {
        didSet {
            guard oldValue != providerVoicePreferences else { return }
            persistProviderVoicePreferences()
            recomputeEffectiveSpeechOutputMode()
        }
    }
    @Published private(set) var audioOutputRouteName: String = "iPhone"
    /// `true` when the current audio output is anything OTHER than the
    /// built-in phone speaker or receiver — i.e. headphones, AirPods,
    /// Bluetooth, AirPlay, USB DAC, car audio, HDMI.
    ///
    /// Drives the UI hint in Settings → Audio: when audio is enabled
    /// but this is `false`, we show a "Connect headphones" warning
    /// because `SpeechOutputService` deliberately drops audio chunks
    /// in that state (to avoid speakerphone feedback into the mic
    /// and the social weirdness of broadcasting translations).
    @Published private(set) var isExternalAudioOutputActive: Bool = SpeechOutputService.currentRouteIsExternal()
    @Published private(set) var usageSummary = UsageSummary(
        todayCost: Decimal(0),
        monthlyCost: Decimal(0),
        totalCost: Decimal(0),
        totalDuration: 0,
        sessionCount: 0
    )
    @Published private(set) var connectionHealth: RealtimeConnectionHealth = .idle
    @Published var isChinaNetworkModeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isChinaNetworkModeEnabled, forKey: Self.chinaNetworkModeEnabledKey)
            englishRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
            geminiRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
            iflytekRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
            groqRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
        }
    }
    @Published var isDebugOverlayEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isDebugOverlayEnabled, forKey: Self.debugOverlayEnabledKey)
        }
    }
    /// Optional user-supplied focus / instructions appended to the AI
    /// summary prompt. E.g. "Focus on technical risks and timeline." or
    /// "Highlight customer objections." If empty, the default prompt is
    /// used. Persisted across launches.
    @Published var summaryCustomInstructions: String {
        didSet {
            UserDefaults.standard.set(summaryCustomInstructions, forKey: Self.summaryCustomInstructionsKey)
        }
    }
    /// How aggressively to buffer microphone audio before sending. Trade-off
    /// between perceived translation latency and stability on weak networks.
    @Published var audioLatencyMode: AudioLatencyMode {
        didSet {
            UserDefaults.standard.set(audioLatencyMode.rawValue, forKey: Self.audioLatencyModeKey)
            audioService.setLatencyMode(audioLatencyMode)
        }
    }
    /// Font size for the on-screen live translation text. Adjustable
    /// from Settings → General → Display. Persisted in UserDefaults
    /// so the user's choice survives launches.
    @Published var liveTranslationFontSize: LiveTranslationFontSize {
        didSet {
            UserDefaults.standard.set(liveTranslationFontSize.rawValue, forKey: Self.liveTranslationFontSizeKey)
        }
    }
    /// Selected output voice per provider (rawValue → voice ID). Persisted
    /// as a JSON-encoded dictionary in UserDefaults. The active OpenAI
    /// voice is propagated to the realtime service on change so the
    /// next session.update carries it.
    @Published var providerVoices: [String: String] {
        didSet {
            persistProviderVoices()
            // Section 5/6 stabilization: only push to providers whose
            // voice value ACTUALLY changed. Previously this called
            // setVoice on all four services on every dictionary
            // mutation — even if the user just picked a new voice
            // for Qwen, OpenAI's session got torn down because its
            // setVoice handler treats any call as "potentially
            // changed" and triggers a teardown when phase=connected.
            // That's the source of the "voice changed when I
            // adjusted something unrelated" reports.
            let changedKeys = providerVoices.filter { oldValue[$0.key] != $0.value }.keys
            for raw in changedKeys {
                guard let provider = RealtimeProviderID(rawValue: raw) else { continue }
                recordDiagnostic(category: "voice",
                                 message: "Voice updated for \(raw) → \(providerVoices[raw] ?? "(nil)")")
                switch provider {
                case .openAI:           englishRealtimeService.setVoice(selectedVoiceID(for: .openAI))
                case .gemini:           geminiRealtimeService.setVoice(selectedVoiceID(for: .gemini))
                case .iflytek:          iflytekRealtimeService.setVoice(selectedVoiceID(for: .iflytek))
                case .groq:             groqRealtimeService.setVoice(selectedVoiceID(for: .groq))
                default: break
                }
            }
            // For backwards compat with paths that mutate the
            // dictionary without going through the per-key change
            // detection (e.g. bulk migration on init), keep these
            // for known-active providers when oldValue is empty —
            // that's the only case where changedKeys would underfire.
            if oldValue.isEmpty {
                englishRealtimeService.setVoice(selectedVoiceID(for: .openAI))
                geminiRealtimeService.setVoice(selectedVoiceID(for: .gemini))
                iflytekRealtimeService.setVoice(selectedVoiceID(for: .iflytek))
                groqRealtimeService.setVoice(selectedVoiceID(for: .groq))
            }
        }
    }
    /// Whether the app keeps translating when sent to the background. When
    /// off (default), backgrounding pauses recording and tears down the
    /// realtime session after a short grace period — matching iOS's
    /// expectation that suspended apps don't hold resources. When on, we
    /// keep audio capture and the websocket alive. This requires the
    /// "Audio, AirPlay, and Picture in Picture" Background Mode in the
    /// Xcode project capabilities; without it, iOS will still suspend us
    /// after ~30 seconds.
    @Published var isBackgroundRunningEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isBackgroundRunningEnabled, forKey: Self.backgroundRunningEnabledKey)
        }
    }
    /// Which realtime provider the app currently routes through. Switching
    /// disconnects the previous backend and connects the new one with the
    /// user's stored API key for that provider.
    @Published var activeProviderID: RealtimeProviderID {
        didSet {
            // Voice engines (e.g. ElevenLabs) are TTS plugins, not
            // translators — they CAN'T be the active translator. If
            // something tries to activate one, snap back to the
            // previous value silently. The UI prevents this via the
            // ProviderDetailView's activation section but this is the
            // belt-and-braces guard for any future callers.
            if activeProviderID.kind == .voiceEngine {
                let recovery = oldValue.kind == .voiceEngine ? .openAI : oldValue
                activeProviderID = recovery
                return
            }
            UserDefaults.standard.set(activeProviderID.rawValue, forKey: Self.activeProviderIDKey)
            guard oldValue != activeProviderID else { return }
            handleActiveProviderChange(from: oldValue)
        }
    }

    /// Which DashScope region Qwen authenticates against. Persisted so
    /// the choice survives app restarts. Pushed to `qwenRealtimeService`
    /// on every change — the service triggers a reconnect when already
    /// connected so the new endpoint takes effect immediately.
    @Published var qwenRegion: QwenRegion {
        didSet {
            UserDefaults.standard.set(qwenRegion.rawValue, forKey: Self.qwenRegionKey)
            guard oldValue != qwenRegion else { return }
            qwenRealtimeService.setRegion(qwenRegion)
            recordDiagnostic(
                category: "config",
                message: "Qwen region: \(oldValue.rawValue) → \(qwenRegion.rawValue)"
            )
        }
    }

    /// High-frequency state (mic levels, activity) lives on a separate object
    /// so its 12 Hz updates don't invalidate every observer of this view model.
    let liveAudio = LiveAudioModel()

    // MARK: - Derived

    var connectionStatusText: String {
        switch apiConnectionState {
        case .idle:
            return "Idle"
        case .connecting:
            return "Connecting"
        case .connected:
            return "Connected"
        case .reconnecting(let attempt):
            return "Reconnecting \(attempt)"
        case .disconnected:
            return "Disconnected"
        case .invalidAPIKey:
            return "Invalid API Key"
        case .serverUnreachable:
            return "Server Unreachable"
        case .error:
            return "Connection Error"
        }
    }

    var connectionStatusColor: Color {
        switch apiConnectionState {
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

    var apiKeyStatusText: String {
        isAPIKeyConfigured ? "Configured" : "Missing"
    }

    var canUseTranslator: Bool {
        // Already recording → let the user tap to stop.
        if recordingState == .recording { return true }
        // Mid-processing transition → block to avoid races.
        if recordingState == .processing { return false }

        // iFLYTEK uses a per-utterance LAZY-CONNECT model: the IAT
        // WebSocket is only opened once audio actually starts flowing.
        // If we required `isConnected` here, the Record button would
        // never enable (no socket → no connection → no audio → no socket).
        // So for iFLYTEK we allow tapping Record from any non-fatal
        // state, as long as credentials are configured.
        if activeProviderID == .iflytek {
            switch apiConnectionState {
            case .invalidAPIKey, .serverUnreachable, .error:
                return false
            default:
                return isAPIKeyConfigured
            }
        }

        // Other providers (OpenAI realtime) expect a live WebSocket
        // before audio capture begins.
        return isConnected && recordingState != .processing
    }

    var translatorButtonUnavailableText: String {
        guard isAPIKeyConfigured else { return "ADD API KEY" }

        switch apiConnectionState {
        case .connecting:
            return "CONNECTING..."
        case .reconnecting(let attempt):
            return "RECONNECTING \(attempt)..."
        case .invalidAPIKey:
            return "CHECK API KEY"
        case .serverUnreachable, .error:
            return "RECONNECT IN SETTINGS"
        case .disconnected, .idle:
            return "WAITING FOR CONNECTION"
        case .connected:
            return "START TRANSLATOR"
        }
    }

    var supportedOutputLanguages: [TranslationLanguage] {
        TranslationLanguage.supported
    }

    /// Languages the user can pick as the SOURCE (input) side.
    /// `.auto` lives at the top — that's the recommended setting for
    /// multilingual meetings where the speaker(s) might switch
    /// languages mid-conversation. Manual selections follow for users
    /// who want to lock the source side (e.g. forcing iFLYTEK to use
    /// its strongest German recognizer regardless of what gets said).
    var supportedSourceLanguages: [TranslationLanguage] {
        [TranslationLanguage.auto] + TranslationLanguage.supported
    }

    /// True if the user has the source picker on "Auto-detect".
    /// Settings UI inspects this to decide whether to show the
    /// "Last detected: X" subtitle vs the picked language flag.
    var isSourceAutoDetect: Bool {
        selectedSourceLanguageID == TranslationLanguage.auto.id
    }

    /// Last source language we observed for an utterance — populated
    /// either by provider metadata (when available) or by on-device
    /// NLLanguageRecognizer. Surfaced in the UI so even in auto mode
    /// the user can see which language is actively being translated.
    @Published private(set) var lastDetectedSourceLanguage: TranslationLanguage?

    // MARK: - Hysteresis state for didDetectSourceLanguage
    //
    // The on-device language detector is noisy on short text — a single
    // English snippet inside a German conversation should NOT flip the
    // header to English. We require two consecutive detections of the
    // same NEW language (via `sourceLanguageHysteresisThreshold`) before
    // committing it as the `lastDetectedSourceLanguage`. These two
    // properties carry the in-flight candidate + its vote count
    // between calls.
    private var pendingDetectedSourceLanguage: TranslationLanguage?
    private var pendingDetectionCount: Int = 0

    var selectedOutputLanguage: TranslationLanguage {
        TranslationLanguage.language(for: selectedOutputLanguageID)
    }

    var selectedSourceLanguage: TranslationLanguage {
        TranslationLanguage.language(for: selectedSourceLanguageID)
    }

    var spokenInputText: String {
        liveTranscript.fullText  // for backwards compatibility / sharing
    }

    var englishText: String {
        outputTranscript.fullText
    }

    // MARK: - Header text (dynamic)

    /// Primary brand line, always constant.
    var mainHeaderTitle: String { "SpeechKey" }

    /// Short summary string used in the Settings → Usage row.
    /// Surfaced here so Settings doesn't have to know about Decimal
    /// formatting or session counts.
    var usageSubtitle: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.maximumFractionDigits = 2
        let today = formatter.string(from: usageSummary.todayCost as NSDecimalNumber) ?? "$0"
        return "Today \(today) · \(usageSummary.sessionCount) sessions"
    }

    /// Centralized active-provider view-state. UI binds to this for any
    /// "what's running right now?" rendering — header subtitle, status
    /// pill, debug overlays. Derived from the underlying ground truth
    /// (`activeProviderID`, `apiConnectionState`, `connectionHealth`).
    var activeProviderState: ActiveProviderViewState {
        ActiveProviderViewState.compose(
            providerID: activeProviderID,
            connectionState: apiConnectionState,
            health: connectionHealth
        )
    }

    /// Secondary line that adapts to the current state. Makes the
    /// translation direction explicit ("Translating to 🇬🇧 English")
    /// instead of the previous static and ambiguous "Live English
    /// translation".
    var mainHeaderSubtitle: String {
        let target = selectedOutputLanguage
        // Direction prefix: "Auto-detect → German", "English → German",
        // or once a language has been detected in auto mode,
        // "Chinese detected → German".
        let direction: String = {
            if isSourceAutoDetect {
                if let detected = lastDetectedSourceLanguage {
                    return "\(detected.flag) \(detected.name) detected → \(target.flag) \(target.name)"
                }
                return "🌐 Auto-detect → \(target.flag) \(target.name)"
            } else {
                let source = selectedSourceLanguage
                return "\(source.flag) \(source.name) → \(target.flag) \(target.name)"
            }
        }()

        switch recordingState {
        case .recording:
            return "\(direction) · LIVE"
        case .processing:
            return "Finishing translation…"
        case .error:
            return "Translation paused · \(direction)"
        case .idle:
            return direction
        }
    }

    // MARK: - Internals

    @Published var outputTranscript = LiveTranscript()

    /// Phase 2 — three-column transcript for Meeting Mode (ZH / EN /
    /// DE). Populated independently of `liveTranscript` /
    /// `outputTranscript` so the legacy single-column UI keeps
    /// working unchanged. The 3-column view (Phase 3) reads from
    /// this store directly.
    let meetingStore = MeetingTranscriptStore()

    /// Phase 2 — single-flight correlation: stamped when a ZH final
    /// is appended to the meeting store, read when the matching EN
    /// final arrives via the output-transcript delegate. The DE
    /// chained-MT path doesn't use this (the secondary delegate
    /// carries `segmentID` explicitly), but ZH and EN have no other
    /// way to connect without changing the existing delegate
    /// signature. Good enough as long as the iFLYTEK Hybrid
    /// pipeline processes one segment at a time end-to-end — true
    /// today since the MT calls are awaited per Chinese final.
    private var pendingMeetingSegmentID: UUID?

    private let audioService = AudioCaptureService.shared
    /// Single dedup gateway for everything flowing into the transcript
    /// models. Sits between the realtime service delegate callbacks
    /// and `liveTranscript` / `outputTranscript`.
    private let transcriptIngest = TranscriptIngest()
    private let transcriptCoordinator = TranscriptCoordinator()
    private let englishRealtimeService = OpenAIRealtimeService(targetLanguageCode: TranslationLanguage.english.realtimeCode)
    private let geminiRealtimeService = GeminiRealtimeService(targetLanguageCode: TranslationLanguage.english.realtimeCode)
    private let iflytekRealtimeService = IFlytekRealtimeService(targetLanguageCode: TranslationLanguage.english.realtimeCode)
    private let groqRealtimeService = GroqRealtimeService(targetLanguageCode: TranslationLanguage.english.realtimeCode)
    /// Cheap-mode OpenAI pipeline (gpt-4o-mini-transcribe + gpt-4o-mini).
    /// Shares the user's OpenAI key with `englishRealtimeService` but is
    /// a separate service so the two can be active independently and so
    /// their phase machines don't share state across user switches.
    private let openAITranscribeService = OpenAITranscribeService(targetLanguageCode: TranslationLanguage.english.realtimeCode)
    /// Qwen3.5-LiveTranslate-Flash realtime service (Alibaba DashScope).
    private let qwenRealtimeService = QwenRealtimeService(targetLanguageCode: TranslationLanguage.english.realtimeCode)
    /// Currently active realtime backend. Switched by the user via the
    /// Providers section. Driven off `activeProviderID`.
    private var activeRealtimeService: any RealtimeTranslationProvider {
        switch activeProviderID {
        case .openAI:           return englishRealtimeService
        case .openAITranscribe: return openAITranscribeService
        case .gemini:           return geminiRealtimeService
        case .iflytek:          return iflytekRealtimeService
        case .groq:             return groqRealtimeService
        case .qwen:             return qwenRealtimeService
        default:                return englishRealtimeService  // others not yet wired up
        }
    }
    private let networkMonitor = NetworkMonitor.shared
    private let transcriptStore = TranscriptStore.shared
    private let diagnosticsStore = DiagnosticsStore.shared
    private let usageStore = UsageStore.shared
    private let speechOutputService = SpeechOutputService.shared
    private let lifecycleCoordinator = SessionLifecycleCoordinator()
    private var cancellables = Set<AnyCancellable>()
    private var currentSessionStartDate: Date?
    private var isEnglishConnected = false
    private var shouldStartAfterConnection = false
    private var networkConnectionState: NetworkConnectionState = .online
    private var hasBootstrapped = false
    private var currentSnapshotID = UUID()
    private var lastSnapshotPersistDate = Date.distantPast
    private var backgroundGraceTask: Task<Void, Never>?
    private var shouldResumeRecordingAfterAudioRecovery = false
    /// Drift-detection counters. Track input vs output character flow over
    /// a sliding window. If the model is generating massively more output
    /// than we have input, it's hallucinating — force a session refresh.
    private var driftWindowStart = Date()
    private var driftInputChars: Int = 0
    private var driftOutputChars: Int = 0
    /// Schedules a one-shot clear of the live transcript after the user
    /// stops recording. The transcript is always saved to history; this
    /// only resets the on-screen workspace so the next session starts
    /// fresh.
    private var liveScreenClearTask: Task<Void, Never>?
    /// Background-driven probe that catches when the main thread is hung
    /// for longer than `Constants.Lifecycle.mainThreadStallThresholdSeconds`.
    /// Stalls get written to diagnostics so we can correlate user-reported
    /// freezes with concrete timestamps.
    private let mainThreadWatchdog = MainThreadStallWatchdog()

    // Bumped to "_v2" so existing installations pick up the new default
    // (off). Otherwise users would be stuck with the previously-saved value
    // of `true` from a prior build.
    //
    // SUPERSEDED by `speechOutputModeKey`. We still read this key once on
    // first launch of the new build to migrate existing users gracefully:
    // a previously-saved `true` becomes `.onDevice` (new recommended mode
    // — fixed voice was the missing piece) and `false` becomes `.off`.
    private static let spokenTranslationEnabledKey = "spokenTranslationEnabled_v2"
    /// New key holding `SpeechOutputMode.rawValue`. Reading this takes
    /// priority over the legacy boolean key above.
    ///
    /// SUPERSEDED by `isAudioEnabledKey` + `providerVoicePreferencesKey`
    /// in the per-provider-audio refactor. The legacy value is read
    /// once on first launch of the new build and migrated:
    ///   * `.off`             → audio disabled
    ///   * `.onDevice`        → audio enabled, iOS voice everywhere
    ///   * `.elevenLabs`      → audio enabled, ElevenLabs voice everywhere
    ///   * `.serverStreaming` → audio enabled, voice prefs default to iOS
    private static let speechOutputModeKey = "speechOutputMode_v1"
    /// Global "play translation audio" toggle. Replaces the four-way
    /// SpeechOutputMode picker — the WHICH voice question moved to
    /// `providerVoicePreferencesKey`, this is purely the WHETHER.
    private static let isAudioEnabledKey = "isAudioEnabled_v1"
    /// JSON-encoded `[providerID.rawValue: VoicePreference.rawValue]`.
    /// Per-provider choice between iOS Voice and ElevenLabs Voice for
    /// text-only translators. Native-audio providers ignore this.
    private static let providerVoicePreferencesKey = "providerVoicePreferences_v1"
    private static let outputLanguageKey = "outputLanguage"
    private static let sourceLanguageKey = "sourceLanguage"
    private static let groqQualityModeKey = "groqQualityMode"
    private static let chinaNetworkModeEnabledKey = "chinaNetworkModeEnabled"
    private static let debugOverlayEnabledKey = "debugOverlayEnabled"
    private static let summaryCustomInstructionsKey = "summaryCustomInstructions"
    private static let audioLatencyModeKey = "audioLatencyMode"
    private static let liveTranslationFontSizeKey = "liveTranslationFontSize"
    private static let providerVoicesKey = "providerVoices_v1"
    private static let backgroundRunningEnabledKey = "backgroundRunningEnabled_v1"
    private static let activeProviderIDKey = "activeProviderID_v1"
    /// UserDefaults key for the Qwen region selector. Stored separately
    /// from `chinaNetworkModeEnabled` because that flag is a global
    /// "China-friendly" toggle (which iFLYTEK uses for jitter tuning),
    /// whereas Qwen's region is a per-provider endpoint switch that
    /// the user picks based on which workspace their DashScope key
    /// was created in. See `QwenRegion` for the architectural rationale.
    private static let qwenRegionKey = "qwenRegion_v1"

    init() {
        // Onboarding Demo Mode flag — loaded BEFORE anything that
        // could observe @Published changes, so first-launch
        // discovery and existing users both land on the right
        // initial state.
        isDemoModeActive = UserDefaults.standard.bool(forKey: Self.demoModeActiveKey)
        isMeetingModeEnabled = UserDefaults.standard.bool(forKey: Self.meetingModeKey)
        useNativeIOSVoiceOverride = UserDefaults.standard.bool(forKey: Self.useNativeVoiceKey)
        // UserDefaults returns 0 for missing Float keys, which would
        // mute everything — sanity-clamp at load time so a fresh
        // install gets 1.0× unity gain, not silence.
        let storedGain = UserDefaults.standard.float(forKey: Self.microphoneGainKey)
        microphoneGain = storedGain >= 1.0 ? min(storedGain, 4.0) : 1.0
        // Section 1 (Phase 3) — load input preference.
        //
        // DEFAULT POLICY CHANGE: the original default was `.automatic`
        // (let iOS pick), but field testing confirmed what we
        // suspected: with Bluetooth headphones connected, iOS forces
        // HFP-Duplex on `.playAndRecord`, which halves the sample
        // rate and noticeably degrades translation quality. The new
        // default `.iPhoneMic` pins input to the built-in iPhone
        // microphone, so:
        //   * INPUT (mic) → iPhone built-in, full 24 kHz, clean
        //   * OUTPUT (TTS playback) → headphones / Bluetooth as
        //     usual; the input lock has no effect on routing of the
        //     output side
        // Users who genuinely want Bluetooth-headset duplex can flip
        // the picker in Settings → Audio → Microphone Source.
        //
        // Migration: existing installs with `.automatic` saved (the
        // initial Phase 3 default) get migrated to `.iPhoneMic` ONCE.
        // If they later deliberately switch back to Automatic, the
        // migration flag stops us from undoing that choice on the
        // next launch.
        let migrated = UserDefaults.standard.bool(forKey: Self.inputPreferenceDefaultMigratedKey)
        let storedInputRaw = UserDefaults.standard.string(forKey: Self.audioInputPreferenceKey)
        let storedInput = storedInputRaw.flatMap(AudioInputPreference.init(rawValue:))
        if !migrated && (storedInput == nil || storedInput == .automatic) {
            // First launch on the new default OR existing user still on
            // the .automatic default → promote to .iPhoneMic.
            audioInputPreference = .iPhoneMic
            UserDefaults.standard.set(AudioInputPreference.iPhoneMic.rawValue,
                                      forKey: Self.audioInputPreferenceKey)
            UserDefaults.standard.set(true, forKey: Self.inputPreferenceDefaultMigratedKey)
        } else {
            audioInputPreference = storedInput ?? .iPhoneMic
        }
        // Output-route preference. Default is `.automatic` — most
        // users want iOS' natural "speaker if nothing connected,
        // headphones if they are" behaviour, which our category
        // options already encode.
        let storedOutput = UserDefaults.standard.string(forKey: Self.audioOutputPreferenceKey)
            .flatMap(AudioOutputPreference.init(rawValue:))
        audioOutputPreference = storedOutput ?? .automatic
        // Theme override. Existing installs predate this setting and
        // shipped a hardcoded `.dark` look, so we default to `.dark`
        // when there's no stored value — preserves visual continuity
        // for upgraders. Fresh installs going forward can flip to
        // `.system` from Settings → Appearance.
        let storedTheme = UserDefaults.standard.string(forKey: Self.colorSchemePreferenceKey)
            .flatMap(ColorSchemePreference.init(rawValue:))
        colorSchemePreference = storedTheme ?? .dark
        selectedOutputLanguageID = UserDefaults.standard.string(forKey: Self.outputLanguageKey) ?? TranslationLanguage.english.id
        // New users default to auto-detect — this is the recommended
        // mode for multilingual meetings. Existing users keep whatever
        // they last picked (loaded straight from UserDefaults). The
        // legacy hard-coded "en" default is preserved as fallback only
        // for the rare case of a corrupt UserDefaults entry.
        selectedSourceLanguageID = UserDefaults.standard.string(forKey: Self.sourceLanguageKey) ?? TranslationLanguage.auto.id
        let savedGroqMode = UserDefaults.standard.string(forKey: Self.groqQualityModeKey).flatMap(GroqQualityMode.init(rawValue:))
        groqQualityMode = savedGroqMode ?? .fast
        // Migration: prefer the new `speechOutputMode_v1` key. If that
        // isn't set, fall back to the legacy boolean and map it:
        //   true  → .onDevice  (was "audio on" — now defaults to the
        //                       fixed-voice on-device synth instead of
        //                       the server's rotating voice)
        //   false → .off
        // Brand-new installs get `.off` so users hear silence until they
        // explicitly choose a mode in Settings → Headphones.
        let migratedLegacySpeechMode: SpeechOutputMode
        if let savedModeRaw = UserDefaults.standard.string(forKey: Self.speechOutputModeKey),
           let savedMode = SpeechOutputMode(rawValue: savedModeRaw) {
            migratedLegacySpeechMode = savedMode
        } else if let legacyBool = UserDefaults.standard.object(forKey: Self.spokenTranslationEnabledKey) as? Bool {
            migratedLegacySpeechMode = legacyBool ? .onDevice : .off
        } else {
            migratedLegacySpeechMode = .off
        }
        // The new-shape state replaces SpeechOutputMode in the UI. Two
        // independent knobs:
        //   `isAudioEnabled`             — global ON/OFF
        //   `providerVoicePreferences`   — per-provider voice source
        // We load explicit saved values if present; otherwise we derive
        // them from the legacy SpeechOutputMode value so existing
        // users don't lose their setup mid-upgrade.
        if UserDefaults.standard.object(forKey: Self.isAudioEnabledKey) != nil {
            isAudioEnabled = UserDefaults.standard.bool(forKey: Self.isAudioEnabledKey)
        } else {
            // Anything other than .off counts as "audio on".
            isAudioEnabled = migratedLegacySpeechMode != .off
        }
        if let prefsData = UserDefaults.standard.data(forKey: Self.providerVoicePreferencesKey),
           let decodedRaw = try? JSONDecoder().decode([String: String].self, from: prefsData) {
            providerVoicePreferences = decodedRaw.compactMapValues(VoicePreference.init(rawValue:))
        } else {
            // Seed every text-only provider with a sensible default
            // derived from the legacy global mode. .elevenLabs persists
            // across text-only providers; .onDevice / .serverStreaming
            // / .off all collapse to iOSVoice — the user's "I want
            // ElevenLabs" intent is the only one that's worth carrying
            // forward globally.
            let migratedPref: VoicePreference = migratedLegacySpeechMode == .elevenLabs ? .elevenLabs : .iosVoice
            providerVoicePreferences = [
                RealtimeProviderID.iflytek.rawValue:           migratedPref,
                RealtimeProviderID.groq.rawValue:              migratedPref,
                RealtimeProviderID.openAITranscribe.rawValue:  migratedPref,
                RealtimeProviderID.anthropic.rawValue:         migratedPref
            ]
        }
        // speechOutputMode is now derived. Seed with the legacy value so
        // the very first push to SpeechOutputService matches the user's
        // expectation; the recompute pass at the end of init() will
        // overwrite this with the correctly-derived value anyway.
        speechOutputMode = migratedLegacySpeechMode
        let savedChinaMode = UserDefaults.standard.object(forKey: Self.chinaNetworkModeEnabledKey) as? Bool
        isChinaNetworkModeEnabled = savedChinaMode ?? true
        let savedDebugOverlay = UserDefaults.standard.object(forKey: Self.debugOverlayEnabledKey) as? Bool
        isDebugOverlayEnabled = savedDebugOverlay ?? false
        summaryCustomInstructions = UserDefaults.standard.string(forKey: Self.summaryCustomInstructionsKey) ?? ""
        let savedLatencyMode = UserDefaults.standard.string(forKey: Self.audioLatencyModeKey)
            .flatMap(AudioLatencyMode.init(rawValue:))
        audioLatencyMode = savedLatencyMode ?? .balanced

        let savedFontSize = UserDefaults.standard.string(forKey: Self.liveTranslationFontSizeKey)
            .flatMap(LiveTranslationFontSize.init(rawValue:))
        liveTranslationFontSize = savedFontSize ?? .large

        // Restore per-provider voice selections (JSON-encoded dict).
        if let data = UserDefaults.standard.data(forKey: Self.providerVoicesKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            providerVoices = decoded
        } else {
            providerVoices = [:]
        }

        // Background-run setting. Defaults to false — user has to opt in.
        let savedBackground = UserDefaults.standard.object(forKey: Self.backgroundRunningEnabledKey) as? Bool
        isBackgroundRunningEnabled = savedBackground ?? false

        // Restore the active realtime provider; default to OpenAI.
        let savedActiveProvider = UserDefaults.standard.string(forKey: Self.activeProviderIDKey)
            .flatMap(RealtimeProviderID.init(rawValue:))
        activeProviderID = savedActiveProvider ?? .openAI

        // Restore the Qwen region selector; default to International
        // because that POP is reachable worldwide. Mainland-China users
        // opt into .china explicitly via the setup sheet.
        let savedQwenRegion = UserDefaults.standard.string(forKey: Self.qwenRegionKey)
            .flatMap(QwenRegion.init(rawValue:))
        qwenRegion = savedQwenRegion ?? .international
        // Derive the runtime SpeechOutputMode from isAudioEnabled +
        // the active provider's voice preference. didSet doesn't fire
        // from inside init for any of the three inputs, so we call the
        // pure recompute directly here — the subsequent
        // `speechOutputService.mode = speechOutputMode` line then
        // picks up the corrected value.
        recomputeEffectiveSpeechOutputMode()
        speechOutputService.mode = speechOutputMode
        // Wire ElevenLabs diagnostic events into the diagnostic store
        // BEFORE the first configureElevenLabs call so the very first
        // "key cached" event is captured. The closure goes through
        // recordDiagnostic which is safe to call from any actor (the
        // diagnostic store hops to its own queue internally).
        speechOutputService.elevenLabsDiagnosticLogger = { [weak self] message in
            self?.recordDiagnostic(category: "elevenlabs", message: message)
        }
        speechOutputService.miniMaxDiagnosticLogger = { [weak self] message in
            self?.recordDiagnostic(category: "minimax", message: message)
        }
        // Route-availability callback. Updates the @Published flag
        // and logs the transition so the user sees in Diagnostics
        // exactly when audio output became available / unavailable.
        speechOutputService.onExternalOutputAvailabilityChanged = { [weak self] isExternal in
            guard let self else { return }
            self.isExternalAudioOutputActive = isExternal
            // Phase 9P — message reflects the corrected gate:
            // unplayable-route now means receiver-only (call-
            // earpiece), not built-in speaker. The speaker is a
            // valid playback destination.
            self.recordDiagnostic(
                category: "audio",
                message: "Audio route playable=\(isExternal) — \(isExternal ? "speaker / headphones / Bluetooth / etc available" : "receiver-only (unusable for translation, expect 'No Output' banner)")"
            )
        }
        // Initial ElevenLabs config push so a user who launches the app
        // with `.elevenLabs` mode already saved doesn't get a single
        // first-sentence fallback to iOS voice before the regular
        // configure path catches up.
        let initialElevenKey = KeychainHelper.shared.getAPIKey(for: .elevenLabs)
        // Use `selectedVoiceID(for:)` rather than reading the raw
        // dictionary directly — the helper validates against the
        // current catalog and falls back to the provider's default
        // when the persisted ID is no longer recognised (e.g. after
        // a voice-list update on an existing install).
        let initialElevenVoice = selectedVoiceID(for: .elevenLabs)
        speechOutputService.configureElevenLabs(apiKey: initialElevenKey, voiceID: initialElevenVoice)
        // Initial MiniMax config push — same rationale as ElevenLabs.
        // The bundle returns nil if the API key is missing (Group
        // ID is optional), which is what `configureMiniMax` already
        // treats as "no MiniMax synthesis".
        let initialMiniMaxBundle = KeychainHelper.shared.getMiniMaxCredentialsBundle()
        let initialMiniMaxVoice = selectedVoiceID(for: .miniMax)
        speechOutputService.configureMiniMax(
            apiKey: initialMiniMaxBundle?.apiKey,
            groupID: initialMiniMaxBundle?.groupID,
            voiceID: initialMiniMaxVoice
        )
        // Wire the paired Apple Watch companion app. The service is
        // a singleton (WCSession itself is) so we just register the
        // command callbacks and push an initial snapshot so the
        // watch face has something to show as soon as it opens. All
        // subsequent pushes happen from `pushWatchSnapshotIfNeeded`,
        // called from the relevant @Published didSet observers.
        // Direct probe: log straight to the diagnostic store BEFORE
        // and AFTER touching WatchSyncService.shared. If neither
        // probe appears in the user's diagnostic export, the entire
        // init path here isn't being reached (meaning the code isn't
        // in the running binary — stale build). If only the BEFORE
        // probe appears, accessing WatchSyncService.shared crashes
        // silently somehow. If both probes appear but no
        // `[watch] init:` from the service itself, the singleton
        // isn't routing through `log()`.
        recordDiagnostic(category: "watch-probe", message: "BEFORE WatchSyncService access")
        WatchSyncService.shared.onToggleRecording = { [weak self] in
            self?.toggleRecording()
        }
        WatchSyncService.shared.onReconnect = { [weak self] in
            self?.retryConnection()
        }
        // Pipe Watch-sync events into the same diagnostic store the
        // user can export. Without this any sync failure (no watch
        // paired, app not installed, push errors) disappears into
        // NSLog where the user can't see it.
        WatchSyncService.shared.diagnosticLogger = { [weak self] message in
            self?.recordDiagnostic(category: "watch", message: message)
        }
        recordDiagnostic(category: "watch-probe", message: "AFTER WatchSyncService wiring (logger set)")

        // Phase 9 — wire the diagnostic stream of the two
        // investigation harnesses into the same `recordDiagnostic`
        // store the user can export from Settings → Diagnostics.
        // Without this their log lines only land in NSLog where
        // the user can't see them.
        LatencyTracer.shared.diagnosticEmit = { [weak self] line in
            // Stamps run on MainActor so a direct call here is
            // safe — no hop needed.
            self?.recordDiagnostic(category: "trace", message: line)
        }
        MainThreadStallDetector.shared.diagnosticEmit = { [weak self] line in
            // probeOnce schedules to main before invoking the
            // hook, so we're already on the MainActor.
            self?.recordDiagnostic(category: "main-stall", message: line)
        }
        MainThreadStallDetector.shared.start()

        pushWatchSnapshotIfNeeded()
        // Push the want-audio knob to the OpenAI service before its
        // first connect attempt so the modality hint goes out with the
        // initial session.update (rather than retro-actively after a
        // toggle). Cheap idempotent call.
        englishRealtimeService.setWantServerAudioOutput(speechOutputMode.wantsProviderNativeAudio)
        englishRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
        geminiRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
        iflytekRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
        groqRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
        openAITranscribeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
        qwenRealtimeService.setChinaNetworkModeEnabled(isChinaNetworkModeEnabled)
        // didSet doesn't fire from inside init — push the persisted
        // region to the Qwen service explicitly so the first connect
        // attempt hits the right DC.
        qwenRealtimeService.setRegion(qwenRegion)
        // Apply the persisted latency mode to the audio service explicitly.
        // The property's didSet doesn't fire for initial assignments inside
        // `init`, so we have to sync it manually here.
        audioService.setLatencyMode(audioLatencyMode)
        // Same story for microphone gain — push persisted value
        // through so a saved 2.0× boost survives the launch.
        audioService.setInputGain(microphoneGain)
        // Section 1 (Phase 3) — input preference. didSet doesn't
        // fire from init, so push it explicitly.
        audioService.setInputPreference(audioInputPreference)
        audioService.setOutputPreference(audioOutputPreference)
        updateSpeechOutputLanguage()
        englishRealtimeService.delegate = self
        geminiRealtimeService.delegate = self
        iflytekRealtimeService.delegate = self
        groqRealtimeService.delegate = self
        openAITranscribeService.delegate = self
        qwenRealtimeService.delegate = self
        englishRealtimeService.updateTargetLanguage(selectedOutputLanguage.realtimeCode)
        geminiRealtimeService.updateTargetLanguage(selectedOutputLanguage.realtimeCode)
        iflytekRealtimeService.updateTargetLanguage(selectedOutputLanguage.realtimeCode)
        groqRealtimeService.updateTargetLanguage(selectedOutputLanguage.realtimeCode)
        openAITranscribeService.updateTargetLanguage(selectedOutputLanguage.realtimeCode)
        qwenRealtimeService.updateTargetLanguage(selectedOutputLanguage.realtimeCode)
        // Source-language propagation. Most relevant for iFLYTEK / Groq /
        // OpenAI Cheap (no auto-detect on the speech-recognition stage).
        // OpenAI Realtime now honours this too (Phase 4 fix) — when the
        // user picks a non-"auto" source, the Realtime session.update
        // includes input_audio_transcription.language to lock the
        // recognizer and stop the "language flips back and forth"
        // failure mode. Gemini stays no-op pending wiring.
        iflytekRealtimeService.updateSourceLanguage(selectedSourceLanguage.realtimeCode)
        groqRealtimeService.updateSourceLanguage(selectedSourceLanguage.realtimeCode)
        openAITranscribeService.updateSourceLanguage(selectedSourceLanguage.realtimeCode)
        qwenRealtimeService.updateSourceLanguage(selectedSourceLanguage.realtimeCode)
        englishRealtimeService.updateSourceLanguage(selectedSourceLanguage.realtimeCode)
        // Groq quality-mode initial sync (didSet doesn't fire from init).
        groqRealtimeService.setQualityMode(groqQualityMode)
        // Propagate persisted voices to the services (didSet doesn't fire
        // for initial assignment).
        englishRealtimeService.setVoice(selectedVoiceID(for: .openAI))
        openAITranscribeService.setVoice(selectedVoiceID(for: .openAITranscribe))
        geminiRealtimeService.setVoice(selectedVoiceID(for: .gemini))
        iflytekRealtimeService.setVoice(selectedVoiceID(for: .iflytek))
        qwenRealtimeService.setVoice(selectedVoiceID(for: .qwen))
        groqRealtimeService.setVoice(selectedVoiceID(for: .groq))
        setupSubscriptions()

        // Trace-hook is left available for emergencies but NOT wired
        // by default — the doubling bug it was built to diagnose is
        // resolved (SwiftUI `.id` identity collision in
        // TranscriptScrollView, fixed in May 2026). When wired, this
        // hook fires on every delta append + every dedup verdict,
        // which floods the diagnostics export. Re-enable manually
        // (`LiveTranscript.diagnosticHook = { … }`) if a new
        // transcript-pipeline mystery surfaces.

        lifecycleCoordinator.install(
            hooks: SessionLifecycleCoordinator.Hooks(
                openService: { [weak self] in
                    self?.connectRealtimeServices()
                },
                refreshUI: { [weak self] in
                    self?.errorMessage = nil
                },
                recordEvent: { [weak self] category, message in
                    self?.recordDiagnostic(category: category, message: message)
                }
            )
        )

        // Subscribe to the watchdog's stall events. The sink runs on main
        // (via `.receive(on:)`), so we can call `recordDiagnostic`
        // directly without any cross-actor capture.
        mainThreadWatchdog.stallSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] elapsed in
                self?.recordDiagnostic(
                    category: "lifecycle",
                    message: "Main thread stalled \(String(format: "%.2f", elapsed))s",
                    severity: "warn"
                )
            }
            .store(in: &cancellables)
        mainThreadWatchdog.start()
    }

    deinit {
        backgroundGraceTask?.cancel()
        // Idle-timer cleanup: schedule a quick main-actor call, but only if
        // the app is still alive. UIKit access from deinit is otherwise
        // undefined behavior.
        #if os(iOS)
        let task = Task { @MainActor in
            UIApplication.shared.isIdleTimerDisabled = false
        }
        _ = task  // silence warning
        #endif
    }

    // MARK: - API key

    func loadAPIKey() {
        // Load keys for every provider that has one stored — they all get
        // configured up-front so switching providers later doesn't need to
        // touch the Keychain again.
        if let openAIKey = KeychainHelper.shared.getAPIKey(for: .openAI), !openAIKey.isEmpty {
            englishRealtimeService.configure(apiKey: openAIKey)
            // The cheap pipeline shares the same Keychain slot — push the
            // OpenAI key through here too so switching to .openAITranscribe
            // later doesn't need a Keychain round-trip first.
            openAITranscribeService.configure(apiKey: openAIKey)
        }
        if let geminiKey = KeychainHelper.shared.getAPIKey(for: .gemini), !geminiKey.isEmpty {
            geminiRealtimeService.configure(apiKey: geminiKey)
        }
        // iFLYTEK uses three credentials. Configure only when all three
        // are present; partial credentials would just fail at connect
        // time anyway.
        if let bundle = KeychainHelper.shared.getIFlytekCredentialsBundle() {
            iflytekRealtimeService.configureCredentials(
                appID: bundle.appID,
                apiKey: bundle.apiKey,
                apiSecret: bundle.apiSecret
            )
        }
        // Groq uses a single API key like OpenAI.
        if let groqKey = KeychainHelper.shared.getAPIKey(for: .groq), !groqKey.isEmpty {
            groqRealtimeService.configure(apiKey: groqKey)
        }
        // Qwen uses a single DashScope API key.
        if let qwenKey = KeychainHelper.shared.getAPIKey(for: .qwen), !qwenKey.isEmpty {
            qwenRealtimeService.configure(apiKey: qwenKey)
        }

        // Decide connect state from the *active* provider's key. iFLYTEK
        // needs all three credentials; for the other providers a single
        // key is sufficient.
        let hasActiveCredentials: Bool = {
            if activeProviderID == .iflytek {
                return KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
            }
            if let key = KeychainHelper.shared.getAPIKey(for: activeProviderID), !key.isEmpty {
                return true
            }
            return false
        }()
        if hasActiveCredentials {
            isAPIKeyConfigured = true
            errorMessage = nil
            lifecycleCoordinator.bootstrap(reason: "api-key-loaded")
        } else {
            isAPIKeyConfigured = false
            apiConnectionState = .invalidAPIKey
            errorMessage = AppError.apiKeyMissing.localizedDescription
            lifecycleCoordinator.teardown(reason: "missing-active-provider-credentials")
        }
    }

    func bootstrap() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        // One-shot audit so any "Continue in Background isn't working"
        // report immediately shows whether the build is even capable
        // of background audio. This was historically the silent
        // failure mode that wasted hours of user-facing debugging.
        recordDiagnostic(
            category: "lifecycle",
            message: BackgroundCapabilityAudit.summary,
            severity: BackgroundCapabilityAudit.hasAudioBackgroundMode ? "info" : "warn"
        )
        reloadSavedSessions()
        reloadUsageSummary()
        // Eager connect: kick the websocket handshake off IMMEDIATELY,
        // synchronously, before any awaits. The previous version
        // nested `loadAPIKey` inside a Task that first awaited
        // `restoreSessionSnapshotIfUseful`, which added the snapshot
        // I/O latency on top of the network handshake — observed as
        // ~10 s of "no translation yet" on the very first Start tap.
        // Snapshot restore only affects the transcript display state
        // and is safe to run in parallel with the network connect.
        loadAPIKey()
        Task { @MainActor in
            await restoreSessionSnapshotIfUseful()
        }
    }

    func setAPIKey(_ key: String) {
        KeychainHelper.shared.saveAPIKey(key)
        isAPIKeyConfigured = true
        configureRealtimeServices(apiKey: key)
        errorMessage = nil
        lifecycleCoordinator.bootstrap(reason: "api-key-saved")
    }

    func clearAPIKey() {
        clearProviderKey(activeProviderID)
    }

    func clearProviderKey(_ provider: RealtimeProviderID) {
        if provider == .iflytek {
            KeychainHelper.shared.deleteIFlytekCredentials()
        } else {
            KeychainHelper.shared.deleteAPIKey(for: provider)
        }

        // Wipe the in-memory key on the service too — otherwise
        // `connect()` keeps sending the now-deleted key against the
        // server, which on Qwen / OpenAI returns HTTP 401 endlessly
        // instead of the expected "no credentials" state.
        // OpenAI Realtime and OpenAI Cheap share the same Keychain
        // slot, so clearing one must wipe both services.
        switch provider {
        case .openAI, .openAITranscribe:
            englishRealtimeService.configure(apiKey: "")
            openAITranscribeService.configure(apiKey: "")
        case .gemini:
            geminiRealtimeService.configure(apiKey: "")
        case .iflytek:
            iflytekRealtimeService.configure(apiKey: "")
        case .groq:
            groqRealtimeService.configure(apiKey: "")
        case .qwen:
            qwenRealtimeService.configure(apiKey: "")
        case .anthropic:
            break   // no wired service yet
        case .elevenLabs:
            // Voice engine — wipe the key in SpeechOutputService too
            // so the next sentence falls back to iOS voice instead
            // of POSTing the now-deleted key against ElevenLabs and
            // taking a 401 round-trip.
            pushElevenLabsConfigurationToSpeechService()
        case .miniMax:
            // Same as ElevenLabs — voice engine. Also wipe the
            // sibling GroupID so a stale Group ID doesn't survive a
            // "delete key" tap (we delete both via the bundle helper
            // on the keychain side; this just refreshes the cached
            // copy in the service).
            KeychainHelper.shared.deleteMiniMaxCredentials()
            pushMiniMaxConfigurationToSpeechService()
        case .deepSeek:
            // MT engine — no in-memory cached key to clear in any
            // service. `resolveMTEndpoint()` re-reads the Keychain
            // on every call, so deleting the key here is sufficient.
            break
        }

        if provider != activeProviderID {
            refreshAPIKeyConfiguredStatus()
            recordDiagnostic(category: "auth", message: "API key cleared for \(provider.rawValue)")
            return
        }
        isAPIKeyConfigured = false
        isEnglishConnected = false
        isConnected = false
        apiConnectionState = .invalidAPIKey
        errorMessage = AppError.apiKeyMissing.localizedDescription
        shouldStartAfterConnection = false
        activeRealtimeService.disconnect()
        lifecycleCoordinator.teardown(reason: "active-provider-key-cleared")
        recordDiagnostic(category: "auth", message: "API key cleared for \(provider.rawValue)")
        if case .recording = recordingState {
            audioService.stopCapture()
            Task { await saveCurrentSessionIfNeeded() }
            recordingState = .idle
            translationActivityState = .idle
            liveAudio.reset()
        }
    }

    // MARK: - Recording

    func toggleRecording() {
        switch recordingState {
        case .idle, .error:
            startRecording()
        case .recording:
            stopRecording(feedback: .rigid)
        case .processing:
            break
        }
    }

    private func startRecording() {
        switch recordingState {
        case .idle, .error:
            break
        case .recording, .processing:
            return
        }

        // Fail-fast checks that don't depend on the websocket: we
        // need credentials + network. Anything else (socket-not-yet-
        // connected) is now handled INSIDE the recording Task by
        // starting audio capture eagerly and letting the provider's
        // internal `audioQueue` buffer the first few seconds until
        // session.updated arrives.
        //
        // Why the change: previously this method returned early on
        // `!isConnected`, which meant the microphone wasn't even
        // armed during the 3–7 s handshake window. Users who
        // started speaking immediately after tapping Start lost
        // those first words completely — they were spoken into a
        // mic that wasn't capturing yet. The fix is to fire up the
        // audio engine right away; the realtime service already
        // queues up to 45 s of pre-handshake audio and drains it
        // when `session.updated` confirms the server is ready.
        guard isAPIKeyConfigured else {
            apiConnectionState = .invalidAPIKey
            errorMessage = AppError.apiKeyMissing.localizedDescription
            Haptics.impact(.light)
            return
        }
        guard networkConnectionState == .online else {
            errorMessage = AppError.noInternet.localizedDescription
            Haptics.impact(.light)
            return
        }

        // Kick off the realtime connect in parallel if it's not
        // already in flight. Audio capture below will start
        // immediately and stream into the provider's audio queue,
        // which holds the chunks until `session.updated` opens the
        // floodgates.
        if !isConnected, apiConnectionState != .connecting {
            recordDiagnostic(category: "lifecycle",
                             message: "Start tapped pre-connect — capturing into local queue while connect handshake completes")
            lifecycleCoordinator.bootstrap(reason: "start-request-prewarm")
        }

        Task {
            let granted = await audioService.requestPermission()
            guard granted else {
                recordingState = .error(AppError.microphonePermissionDenied.localizedDescription)
                return
            }

            do {
                cancelLiveScreenClear()
                clearTranscripts()
                resetDriftCounters()
                currentSessionStartDate = Date()
                try await audioService.startCapture()
                // Phase 9M — pre-warm the output engine NOW so
                // iOS commits the Bluetooth A2DP route to AirPods
                // (or whatever external is connected). Without
                // active output samples right after setActive(true),
                // iOS falls back to the built-in receiver and the
                // UI shows "No Output" until the first TTS chunk
                // arrives, which may never happen if the user
                // exits before speaking. Pre-warm pushes silent
                // samples through realtimeAudioEngine, locking
                // the route to A2DP for the rest of the session.
                speechOutputService.prewarmOutputEngine()
                lifecycleCoordinator.transitionTo(.engineReady, reason: "audio-capture-started")
                recordingState = .recording
                translationActivityState = .listening
                lifecycleCoordinator.transitionTo(.active, reason: "recording-started")
                liveAudio.markMicrophoneActive()
                errorMessage = nil
                Haptics.impact(.medium)
            } catch let appError as AppError {
                recordingState = .error(appError.localizedDescription)
                translationActivityState = .error
                liveAudio.reset()
                errorMessage = appError.localizedDescription
            } catch {
                let appError = AppError.audioSetupFailed(error.localizedDescription)
                recordingState = .error(appError.localizedDescription)
                translationActivityState = .error
                liveAudio.reset()
                errorMessage = appError.localizedDescription
            }
        }
    }

    private func stopRecording(feedback: Haptics.Style = .light) {
        guard case .recording = recordingState else { return }
        shouldResumeRecordingAfterAudioRecovery = false
        audioService.stopCapture()
        // Seal the current streaming text so it becomes a final segment.
        liveTranscript.sealStreaming()
        outputTranscript.sealStreaming()
        Task { await saveCurrentSessionIfNeeded() }
        recordingState = .idle
        translationActivityState = .idle
        lifecycleCoordinator.transitionTo(.serviceReady, reason: "recording-stopped")
        liveAudio.reset()
        Haptics.impact(feedback)
        // Free playback engine resources between sessions.
        speechOutputService.shutdownEngine()
        // After a grace period, clear the on-screen workspace so the user
        // sees a fresh slate on their next visit. The full transcript is
        // safely stored in history.
        scheduleLiveScreenClear()
    }

    private func scheduleLiveScreenClear() {
        liveScreenClearTask?.cancel()
        liveScreenClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Constants.Lifecycle.liveScreenIdleClearSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self = self else { return }
                // Don't wipe if the user has started a new recording in the
                // meantime.
                guard self.recordingState == .idle else { return }
                self.clearTranscripts()
            }
        }
    }

    private func cancelLiveScreenClear() {
        liveScreenClearTask?.cancel()
        liveScreenClearTask = nil
    }

    func retryConnection() {
        errorMessage = nil
        recordDiagnostic(category: "connection", message: "Manual reconnect requested")
        lifecycleCoordinator.bootstrap(reason: "manual-retry")
    }

    // MARK: - Scene phase / lifecycle

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            backgroundGraceTask?.cancel()
            backgroundGraceTask = nil
            endBackgroundTask()
            recordDiagnostic(category: "lifecycle", message: "App became active")
            guard isAPIKeyConfigured else { return }
            if !isConnected || apiConnectionState == .connecting || apiConnectionState == .disconnected {
                errorMessage = nil
                lifecycleCoordinator.bootstrap(reason: "scene-active")
            }
        case .background:
            persistSessionSnapshot(force: true)

            if isBackgroundRunningEnabled {
                // User opted in. Keep everything running. We additionally
                // begin a UIBackgroundTask so iOS gives us extra runtime
                // even if the "Background Audio" capability isn't enabled
                // in the project — the task buys ~30 seconds either way,
                // and if the capability IS set, the audio session keeps
                // the app alive indefinitely.
                recordDiagnostic(category: "lifecycle", message: "Backgrounded — continuing (background-run enabled)")
                beginBackgroundTask()
                return
            }

            recordDiagnostic(category: "lifecycle", message: "App entered background — starting grace period")
            // Don't tear the websocket down immediately. A short backgrounding
            // (control center, notification reply) shouldn't kill the session.
            backgroundGraceTask?.cancel()
            backgroundGraceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Constants.Lifecycle.backgroundGracePeriodSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.tearDownForBackground()
            }
            if case .recording = recordingState {
                audioService.stopCapture()
                liveTranscript.sealStreaming()
                outputTranscript.sealStreaming()
                Task { await self.saveCurrentSessionIfNeeded() }
                recordingState = .idle
                translationActivityState = .idle
                liveAudio.reset()
                // This is informational, not an error. Surfacing it as a
                // banner was confusing — log instead.
                recordDiagnostic(category: "lifecycle", message: "Recording paused (app backgrounded, bg-run disabled)")
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    // MARK: - UIBackgroundTask handle

    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    private func beginBackgroundTask() {
        #if os(iOS)
        endBackgroundTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "SpeechKey.Realtime") { [weak self] in
            // Expiration handler — called by iOS just before it suspends
            // the app. We have to end the task ourselves and tear down.
            Task { @MainActor [weak self] in
                self?.recordDiagnostic(
                    category: "lifecycle",
                    message: "Background task expiring — tearing down",
                    severity: "warn"
                )
                self?.endBackgroundTask()
                await self?.tearDownForBackground()
            }
        }
        #endif
    }

    private func endBackgroundTask() {
        #if os(iOS)
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
        #endif
    }

    private func tearDownForBackground() async {
        recordDiagnostic(category: "lifecycle", message: "Grace period elapsed; closing realtime session")
        activeRealtimeService.disconnect()
        lifecycleCoordinator.teardown(reason: "background-grace-expired")
        isEnglishConnected = false
        isConnected = false
        apiConnectionState = .disconnected
    }

    // MARK: - Transcript management

    func clearTranscripts() {
        transcriptCoordinator.reset()
        liveTranscript.reset()
        outputTranscript.reset()
        pinyinText = ""
        currentSnapshotID = UUID()
        persistSessionSnapshot(force: true)
        // Wipe the language-detection state so a provider switch /
        // session reset doesn't carry stale "Detected: German" header
        // text into a fresh English conversation.
        lastDetectedSourceLanguage = nil
        pendingDetectedSourceLanguage = nil
        pendingDetectionCount = 0
        // Phase 2 — drop the 3-column meeting state along with the
        // single-column transcripts. Without this, a Clear button
        // press would wipe the legacy UI but leave the meeting view
        // showing stale ZH/EN/DE segments from a previous session.
        meetingStore.reset()
        pendingMeetingSegmentID = nil
    }

    // MARK: - Setup

    private func setupSubscriptions() {
        networkMonitor.connectionStateSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.recordDiagnostic(category: "network", message: "Network changed to \(state == .online ? "online" : "offline")")
                self?.handleNetworkStateChange(state)
            }
            .store(in: &cancellables)

        audioService.interruptionSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] interruption in
                self?.recordDiagnostic(category: "audio", message: "Audio interruption: \(interruption)")
                self?.handleAudioInterruption(interruption)
            }
            .store(in: &cancellables)

        audioService.audioDataSubject
            .sink { [weak self] data in
                // Route to whichever provider is currently active.
                self?.activeRealtimeService.sendAudioData(data)
            }
            .store(in: &cancellables)

        // Audio level updates are already throttled at the source (12 Hz) and
        // emitted on main, so we don't need another `.receive(on:)` hop.
        audioService.audioLevelSubject
            .sink { [weak self] levels in
                guard let self = self else { return }
                let isRecording = self.recordingState == .recording
                self.liveAudio.updateLevels(levels, whileRecording: isRecording)
            }
            .store(in: &cancellables)

        audioService.routeChangeSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] routeName in
                self?.audioOutputRouteName = routeName
            }
            .store(in: &cancellables)

        audioService.diagnosticSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                self?.recordDiagnostic(category: "audio", message: message)
            }
            .store(in: &cancellables)

        // Forward Gemini-specific diagnostics into the same debug report
        // stream so close-reasons, setup errors, etc. are visible to the
        // user in Share Debug Report.
        geminiRealtimeService.diagnosticSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                self?.recordDiagnostic(category: "gemini", message: message)
            }
            .store(in: &cancellables)
        iflytekRealtimeService.diagnosticSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                self?.recordDiagnostic(category: "iflytek", message: message)
            }
            .store(in: &cancellables)
        groqRealtimeService.diagnosticSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                self?.recordDiagnostic(category: "groq", message: message)
            }
            .store(in: &cancellables)
        openAITranscribeService.diagnosticSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                self?.recordDiagnostic(category: "openai-cheap", message: message)
            }
            .store(in: &cancellables)
        qwenRealtimeService.diagnosticSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                self?.recordDiagnostic(category: "qwen", message: message)
            }
            .store(in: &cancellables)
    }

    private func configureRealtimeServices(apiKey: String) {
        // The legacy `apiKey` parameter is the OpenAI key (loaded by
        // `loadAPIKey`). Configure the OpenAI services with it — both
        // the realtime translations websocket AND the cheap-mode
        // transcribe+mini pipeline use the same `platform.openai.com`
        // credential. Other providers read their own per-provider keys
        // from the Keychain on demand.
        englishRealtimeService.configure(apiKey: apiKey)
        openAITranscribeService.configure(apiKey: apiKey)
        if let geminiKey = KeychainHelper.shared.getAPIKey(for: .gemini), !geminiKey.isEmpty {
            geminiRealtimeService.configure(apiKey: geminiKey)
        }
        if let bundle = KeychainHelper.shared.getIFlytekCredentialsBundle() {
            iflytekRealtimeService.configureCredentials(
                appID: bundle.appID,
                apiKey: bundle.apiKey,
                apiSecret: bundle.apiSecret
            )
        }
        if let groqKey = KeychainHelper.shared.getAPIKey(for: .groq), !groqKey.isEmpty {
            groqRealtimeService.configure(apiKey: groqKey)
        }
        if let qwenKey = KeychainHelper.shared.getAPIKey(for: .qwen), !qwenKey.isEmpty {
            qwenRealtimeService.configure(apiKey: qwenKey)
        }
    }

    /// Token that's true while a `connectRealtimeServices()` call is
    /// already in flight on the current run-loop cycle. Without this,
    /// parallel triggers from scenePhase, network-online notifications,
    /// and view onAppear could double-connect the same provider, which
    /// races inside the service phase machine. Reset back to false the
    /// moment we return from the connect call (the actual websocket
    /// dial proceeds asynchronously on the service's own queue).
    private var connectInFlight = false

    private func connectRealtimeServices() {
        // Connect-debouncing: if another call into this method is
        // already wiring things up, trust it to finish — duplicate
        // dials produced "stuck Connecting…" races during foreground
        // recovery on poor networks.
        guard !connectInFlight else {
            recordDiagnostic(
                category: "connection",
                message: "[\(activeProviderID.rawValue)] Connect requested but another connect is in flight — skipping"
            )
            return
        }
        connectInFlight = true
        defer { connectInFlight = false }

        guard networkConnectionState == .online else {
            isEnglishConnected = false
            isConnected = false
            apiConnectionState = .serverUnreachable
            errorMessage = AppError.noInternet.localizedDescription
            return
        }

        isEnglishConnected = false
        isConnected = false
        apiConnectionState = .connecting
        lifecycleCoordinator.transitionTo(.serviceConnecting, reason: "connectRealtimeServices")
        recordDiagnostic(category: "connection", message: "[\(activeProviderID.rawValue)] Connecting realtime service")
        connectionHealth = RealtimeConnectionHealth(
            quality: .degraded,
            latencyMs: connectionHealth.latencyMs,
            queuedAudioChunks: connectionHealth.queuedAudioChunks,
            droppedAudioChunks: connectionHealth.droppedAudioChunks,
            reconnectAttempts: connectionHealth.reconnectAttempts,
            lastEventDescription: "Connecting",
            sentAudioChunks: connectionHealth.sentAudioChunks,
            receivedOutputAudioChunks: connectionHealth.receivedOutputAudioChunks,
            receivedTranscriptDeltas: connectionHealth.receivedTranscriptDeltas
        )
        activeRealtimeService.connect()
    }

    private func updateConnectionState() {
        isConnected = isEnglishConnected
    }

    /// Compute the runtime `SpeechOutputMode` from the three user-facing
    /// inputs (`isAudioEnabled`, `activeProviderID`,
    /// `providerVoicePreferences`) and assign it to `speechOutputMode`.
    /// This is the single point where the high-level UI state collapses
    /// into the low-level enum the audio service actually consumes.
    ///
    /// Resolution table:
    ///   * audio off                              → .off
    ///   * audio on + native-audio provider       → .serverStreaming
    ///   * audio on + text-only + iOS pref        → .onDevice
    ///   * audio on + text-only + ElevenLabs pref + key configured → .elevenLabs
    ///   * audio on + text-only + ElevenLabs pref + no key         → .onDevice  (graceful fallback so the user hears SOMETHING)
    ///
    /// Safe to call repeatedly — assignment is no-op when the value
    /// hasn't changed (the @Published didSet guards on equality).
    private func recomputeEffectiveSpeechOutputMode() {
        let resolved: SpeechOutputMode
        if !isAudioEnabled {
            resolved = .off
        } else if activeProviderID.hasNativeAudio && !useNativeIOSVoiceOverride {
            // Section 7: when the override is on, even providers
            // that stream their own native audio fall back to the
            // user's per-provider voice preference (iOS Voice by
            // default). Gives users a stable, predictable voice
            // when they find the streamed neural voice rotates
            // across reconnects.
            resolved = .serverStreaming
        } else {
            let pref = providerVoicePreferences[activeProviderID.rawValue] ?? .iosVoice
            switch pref {
            case .iosVoice:
                resolved = .onDevice
            case .elevenLabs:
                // Fall back to iOS if the ElevenLabs key isn't there —
                // an unset key + .elevenLabs would otherwise produce
                // silence (the service's speakViaElevenLabs guards on
                // a non-empty key and just NSLogs a skip). Better to
                // hear the iOS voice than nothing.
                let hasKey = (KeychainHelper.shared.getAPIKey(for: .elevenLabs)?.isEmpty == false)
                resolved = hasKey ? .elevenLabs : .onDevice
            case .miniMax:
                // MiniMax only needs an API key — the Group ID is
                // optional (newer accounts don't expose one, the
                // server derives it from the key). The bundle helper
                // returns non-nil whenever the API key slot is
                // populated, so checking the bundle is equivalent
                // to checking the key alone but keeps the call site
                // symmetric with the other engines.
                let hasBundle = (KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil)
                resolved = hasBundle ? .miniMax : .onDevice
            }
        }
        guard resolved != speechOutputMode else { return }
        recordDiagnostic(
            category: "config",
            message: "Effective speech mode \(speechOutputMode.rawValue) → \(resolved.rawValue) (audio=\(isAudioEnabled), provider=\(activeProviderID.rawValue))"
        )
        speechOutputMode = resolved
    }

    private func persistProviderVoicePreferences() {
        let raw = providerVoicePreferences.mapValues { $0.rawValue }
        guard let data = try? JSONEncoder().encode(raw) else { return }
        UserDefaults.standard.set(data, forKey: Self.providerVoicePreferencesKey)
    }

    /// Called when the user picks a different provider in Settings.
    /// Disconnects the previous backend, fully clears any lingering state
    /// from it (transcripts, in-flight TTS audio, drift counters), then
    /// configures and connects the new one. This is what makes the
    /// transition feel clean instead of "old text + new text appended".
    private func handleActiveProviderChange(from oldProvider: RealtimeProviderID) {
        recordDiagnostic(category: "connection", message: "Active provider: \(oldProvider.displayName) → \(activeProviderID.displayName)")
        refreshAPIKeyConfiguredStatus()
        // Watch face shows the active provider's display name — push
        // the change so it doesn't show the old provider until the
        // next transcript-driven push happens by accident.
        pushWatchSnapshotIfNeeded()

        // A provider switch is a hard session boundary. The lifecycle
        // coordinator may still be in `.serviceReady` / `.active` from the
        // previous backend; if we call `bootstrap()` from that state it will
        // intentionally short-circuit and only refresh UI. Tear down first so
        // the newly selected provider always gets an actual connect attempt
        // without requiring an app restart.
        lifecycleCoordinator.teardown(reason: "provider-switch-\(oldProvider.rawValue)-to-\(activeProviderID.rawValue)")
        connectInFlight = false
        backgroundGraceTask?.cancel()
        backgroundGraceTask = nil

        let wasRecording = recordingState == .recording
        if wasRecording {
            audioService.stopCapture()
            liveTranscript.sealStreaming()
            outputTranscript.sealStreaming()
            recordingState = .idle
            translationActivityState = .idle
            shouldStartAfterConnection = false
        }

        // Disconnect the previous service so audio doesn't keep flowing
        // to it AND the server doesn't keep streaming responses to us.
        switch oldProvider {
        case .openAI:           englishRealtimeService.disconnect()
        case .openAITranscribe: openAITranscribeService.disconnect()
        case .gemini:           geminiRealtimeService.disconnect()
        case .iflytek:          iflytekRealtimeService.disconnect()
        case .groq:             groqRealtimeService.disconnect()
        case .qwen:             qwenRealtimeService.disconnect()
        default:                break
        }

        // Clean slate: clear transcript state, kill any in-flight TTS
        // playback, reset drift detection. Without this the new
        // provider's first delta is appended to whatever the old provider
        // had on screen, which looks like duplicated content.
        clearTranscripts()
        resetDriftCounters()
        // Service-A dedup memory is irrelevant for Service-B — flush it
        // so an identical first delta from B isn't suppressed.
        transcriptIngest.resetAll()
        speechOutputService.stop()
        translationActivityState = .idle
        liveAudio.reset()

        // The active provider just changed, so the effective runtime
        // SpeechOutputMode needs to follow. Native-audio providers
        // collapse to .serverStreaming when audio is on; text-only
        // providers honour the new provider's voice preference (which
        // may differ from the previous provider's — that's the whole
        // point of per-provider preferences).
        recomputeEffectiveSpeechOutputMode()

        // Reset connection-bound state.
        isEnglishConnected = false
        isConnected = false
        apiConnectionState = .idle
        errorMessage = nil

        // Configure + connect the newly-active service. iFLYTEK uses its
        // dedicated three-credential bundle; everyone else uses the
        // single-string Keychain entry.
        let hasCredentials: Bool
        switch activeProviderID {
        case .openAI:
            if let key = KeychainHelper.shared.getAPIKey(for: .openAI), !key.isEmpty {
                englishRealtimeService.configure(apiKey: key)
                hasCredentials = true
            } else {
                hasCredentials = false
            }
        case .openAITranscribe:
            // Shares the OpenAI Keychain slot — see KeychainHelper.
            if let key = KeychainHelper.shared.getAPIKey(for: .openAITranscribe), !key.isEmpty {
                openAITranscribeService.configure(apiKey: key)
                hasCredentials = true
            } else {
                hasCredentials = false
            }
        case .gemini:
            if let key = KeychainHelper.shared.getAPIKey(for: .gemini), !key.isEmpty {
                geminiRealtimeService.configure(apiKey: key)
                hasCredentials = true
            } else {
                hasCredentials = false
            }
        case .iflytek:
            if let bundle = KeychainHelper.shared.getIFlytekCredentialsBundle() {
                iflytekRealtimeService.configureCredentials(
                    appID: bundle.appID,
                    apiKey: bundle.apiKey,
                    apiSecret: bundle.apiSecret
                )
                hasCredentials = true
            } else {
                hasCredentials = false
            }
        case .groq:
            if let key = KeychainHelper.shared.getAPIKey(for: .groq), !key.isEmpty {
                groqRealtimeService.configure(apiKey: key)
                hasCredentials = true
            } else {
                hasCredentials = false
            }
        case .qwen:
            if let key = KeychainHelper.shared.getAPIKey(for: .qwen), !key.isEmpty {
                qwenRealtimeService.configure(apiKey: key)
                hasCredentials = true
            } else {
                hasCredentials = false
            }
        default:
            hasCredentials = false
        }

        if hasCredentials {
            activeRealtimeService.updateTargetLanguage(selectedOutputLanguage.realtimeCode)
            activeRealtimeService.setVoice(selectedVoiceID(for: activeProviderID))
            lifecycleCoordinator.bootstrap(reason: "provider-switch")
        } else {
            apiConnectionState = .invalidAPIKey
            errorMessage = "No credentials configured for \(activeProviderID.displayName). Add them in Settings → AI Providers."
            lifecycleCoordinator.teardown(reason: "provider-switch-missing-credentials")
        }
    }

    private func handleNetworkStateChange(_ state: NetworkConnectionState) {
        networkConnectionState = state

        switch state {
        case .online:
            if isAPIKeyConfigured && (apiConnectionState == .serverUnreachable || apiConnectionState == .disconnected) {
                errorMessage = nil
                lifecycleCoordinator.bootstrap(reason: "network-online")
            }
        case .offline:
            activeRealtimeService.disconnect()
            lifecycleCoordinator.teardown(reason: "network-offline")
            shouldResumeRecordingAfterAudioRecovery = false
            if case .recording = recordingState {
                audioService.stopCapture()
                liveTranscript.sealStreaming()
                outputTranscript.sealStreaming()
                Task { await self.saveCurrentSessionIfNeeded() }
                recordingState = .idle
                translationActivityState = .idle
                liveAudio.reset()
            }
            isEnglishConnected = false
            isConnected = false
            apiConnectionState = .serverUnreachable
            errorMessage = AppError.noInternet.localizedDescription
            shouldStartAfterConnection = false
            persistSessionSnapshot(force: true)
        }
    }

    private func handleAudioInterruption(_ interruption: AudioCaptureInterruption) {
        switch interruption {
        case .began:
            if case .recording = recordingState {
                shouldResumeRecordingAfterAudioRecovery = true
                liveTranscript.sealStreaming()
                outputTranscript.sealStreaming()
                Task { await self.saveCurrentSessionIfNeeded() }
                recordingState = .idle
            }
            translationActivityState = .idle
            liveAudio.reset()
            errorMessage = "Audio was interrupted. Reconnecting microphone…"
        case .ended(let shouldResume):
            if shouldResume, shouldResumeRecordingAfterAudioRecovery {
                shouldResumeRecordingAfterAudioRecovery = false
                errorMessage = nil
                lifecycleCoordinator.bootstrap(reason: "audio-interruption-ended")
                startRecording()
            } else if shouldResume {
                errorMessage = "Audio is available again."
            }
        case .mediaServicesReset:
            if case .recording = recordingState {
                shouldResumeRecordingAfterAudioRecovery = true
                liveTranscript.sealStreaming()
                outputTranscript.sealStreaming()
                Task { await self.saveCurrentSessionIfNeeded() }
                recordingState = .idle
            }
            translationActivityState = .idle
            liveAudio.reset()
            errorMessage = "Audio system was reset. Rebuilding audio session…"
            if shouldResumeRecordingAfterAudioRecovery {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    guard let self, self.shouldResumeRecordingAfterAudioRecovery else { return }
                    self.shouldResumeRecordingAfterAudioRecovery = false
                    self.lifecycleCoordinator.bootstrap(reason: "media-services-reset")
                    self.startRecording()
                }
            }
        }
    }

    // MARK: - Persistence helpers

    func reloadSavedSessions() {
        Task { [weak self] in
            guard let self = self else { return }
            let sessions = await self.transcriptStore.loadSessions()
            await MainActor.run {
                self.savedSessions = sessions
            }
        }
    }

    func reloadUsageSummary() {
        Task { [weak self] in
            guard let self = self else { return }
            let summary = await self.usageStore.loadSummary()
            await MainActor.run {
                self.usageSummary = summary
            }
        }
    }

    func refreshAudioOutputRoute() {
        audioOutputRouteName = audioService.currentOutputRouteDescription()
    }

    func testSpokenTranslationOutput() {
        speechOutputService.speakPreview()
    }

    // MARK: - Language changes

    private func applyOutputLanguageChange() {
        let language = selectedOutputLanguage
        UserDefaults.standard.set(language.id, forKey: Self.outputLanguageKey)
        speechOutputService.stop()
        updateSpeechOutputLanguage()

        // Propagate to both services so a future provider switch picks up
        // the right language. The active one triggers an internal refresh.
        englishRealtimeService.updateTargetLanguage(language.realtimeCode)
        geminiRealtimeService.updateTargetLanguage(language.realtimeCode)
        iflytekRealtimeService.updateTargetLanguage(language.realtimeCode)
        groqRealtimeService.updateTargetLanguage(language.realtimeCode)
        openAITranscribeService.updateTargetLanguage(language.realtimeCode)
        qwenRealtimeService.updateTargetLanguage(language.realtimeCode)
        recordDiagnostic(category: "language", message: "Switched output language to \(language.id)")

        // Don't disturb an active recording; the API supports mid-session
        // language switches.
    }

    private func applySourceLanguageChange() {
        let language = selectedSourceLanguage
        // OpenAI / Gemini auto-detect; their `updateSourceLanguage` is
        // a no-op (default protocol implementation). iFLYTEK's override
        // triggers a reconnect so the next IAT opening frame announces
        // the new language.
        englishRealtimeService.updateSourceLanguage(language.realtimeCode)
        geminiRealtimeService.updateSourceLanguage(language.realtimeCode)
        iflytekRealtimeService.updateSourceLanguage(language.realtimeCode)
        groqRealtimeService.updateSourceLanguage(language.realtimeCode)
        openAITranscribeService.updateSourceLanguage(language.realtimeCode)
        qwenRealtimeService.updateSourceLanguage(language.realtimeCode)
        recordDiagnostic(category: "language", message: "Switched source language to \(language.id)")
    }

    private func updateSpeechOutputLanguage() {
        let language = selectedOutputLanguage
        speechOutputService.voiceIdentifier = language.speechVoiceIdentifier
        speechOutputService.previewPhrase = language.testPhrase
    }

    func deleteSavedSession(_ session: ConversationSession) {
        Task { [weak self] in
            guard let self = self else { return }
            await self.transcriptStore.deleteSession(id: session.id)
            let sessions = await self.transcriptStore.loadSessions()
            await MainActor.run {
                self.savedSessions = sessions
            }
        }
    }

    /// Persist a freshly-generated summary onto its session so we don't
    /// re-call the LLM the next time the user opens the transcript.
    func cacheSummary(_ summary: MeetingSummary, for session: ConversationSession) {
        Task { [weak self] in
            guard let self = self else { return }
            var updated = session
            updated.cachedSummary = summary
            updated.cachedSummaryPromptVersion = Constants.Prompts.promptVersion
            await self.transcriptStore.updateSession(updated)
            let sessions = await self.transcriptStore.loadSessions()
            await MainActor.run {
                self.savedSessions = sessions
            }
        }
    }

    private func saveCurrentSessionIfNeeded() async {
        let spoken = liveTranscript.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = outputTranscript.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty || !translation.isEmpty else {
            currentSessionStartDate = nil
            return
        }

        let startDate = currentSessionStartDate ?? Date()
        let pinyin = pinyinText.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = ConversationSession(
            id: UUID(),
            title: Self.sessionTitle(from: spoken, fallback: translation),
            date: startDate,
            duration: Date().timeIntervalSince(startDate),
            inputLanguageDescription: "Multilingual",
            outputLanguageCode: selectedOutputLanguage.realtimeCode,
            spokenInput: spoken,
            pinyinInput: pinyin,
            translation: translation,
            tags: []
        )
        await transcriptStore.saveSession(session)
        // Log per-provider, so the Settings Usage screen can break out
        // costs accurately. The `mode` argument only matters for Groq
        // (fast vs quality pricing differs ~3x); other providers ignore.
        let modeTag: String? = {
            if activeProviderID == .groq {
                return groqQualityMode == .quality ? "quality" : "fast"
            }
            return nil
        }()
        let modelDescriptor: String = {
            switch activeProviderID {
            case .openAI:           return Constants.API.model
            case .openAITranscribe: return "openai-\(Constants.API.openAITranscribeSTTModel)+\(Constants.API.openAITranscribeChatModel)"
            case .iflytek:          return "iflytek-iat+xftrans"
            case .groq:             return "groq-\(groqQualityMode.whisperModel)+\(groqQualityMode.llamaModel)"
            case .qwen:             return Constants.API.qwenLiveTranslateModel
            default:                return activeProviderID.rawValue
            }
        }()
        await usageStore.recordTranslationSession(
            date: session.date,
            duration: session.duration,
            provider: activeProviderID,
            mode: modeTag,
            modelDescriptor: modelDescriptor
        )
        let sessions = await transcriptStore.loadSessions()
        let summary = await usageStore.loadSummary()
        await MainActor.run {
            self.savedSessions = sessions
            self.usageSummary = summary
            self.currentSessionStartDate = nil
            self.persistSessionSnapshot(force: true)
        }
    }

    private func persistSessionSnapshot(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastSnapshotPersistDate) > 2 else { return }
        lastSnapshotPersistDate = now

        let snapshot = currentSessionSnapshot(updatedAt: now)
        diagnosticsStore.saveSnapshot(snapshot)
    }

    // MARK: - Onboarding helpers

    /// `true` when the user picked "Try Demo Mode" on the welcome
    /// step instead of entering an API key. Persists in
    /// UserDefaults so the flag survives app restarts. The actual
    /// demo-data rendering in `TranslationView` reads this flag and
    /// shows a static sample conversation + a clear "Demo Mode"
    /// banner.
    ///
    /// `@Published` so SwiftUI views re-render when the user
    /// toggles demo mode off from Settings.
    @Published var isDemoModeActive: Bool {
        didSet {
            guard oldValue != isDemoModeActive else { return }
            UserDefaults.standard.set(isDemoModeActive, forKey: Self.demoModeActiveKey)
        }
    }

    static let demoModeActiveKey = "onboarding.demoModeActive"

    /// Meeting Mode (Stabilization Phase 2, Section 3). When on, the
    /// main view trims waveform + status chrome and gives the
    /// transcript card maximum vertical real estate — designed for
    /// conference-table viewing where every line counts. Persists
    /// in UserDefaults so a meeting can resume the layout the user
    /// last left it in.
    @Published var isMeetingModeEnabled: Bool {
        didSet {
            guard oldValue != isMeetingModeEnabled else { return }
            UserDefaults.standard.set(isMeetingModeEnabled, forKey: Self.meetingModeKey)
        }
    }
    static let meetingModeKey = "ui.meetingMode_v1"

    /// "Use Native iPhone Voice" — Section 7. When on, the speech
    /// output pipeline falls back to AVSpeechSynthesizer even for
    /// providers that ship their own native audio stream (OpenAI
    /// Realtime, Qwen, Gemini). Useful when the user finds the
    /// provider voice unstable / inconsistent across reconnects
    /// (the original Section 6 voice-change report).
    ///
    /// Persists in UserDefaults so the choice survives restarts.
    /// Re-resolves `recomputeEffectiveSpeechOutputMode` on flip so
    /// the next sentence routes through the chosen engine.
    @Published var useNativeIOSVoiceOverride: Bool {
        didSet {
            guard oldValue != useNativeIOSVoiceOverride else { return }
            UserDefaults.standard.set(useNativeIOSVoiceOverride, forKey: Self.useNativeVoiceKey)
            recomputeEffectiveSpeechOutputMode()
            recordDiagnostic(
                category: "config",
                message: "Native iOS Voice override \(useNativeIOSVoiceOverride ? "ENABLED" : "DISABLED")"
            )
        }
    }
    static let useNativeVoiceKey = "audio.useNativeIOSVoiceOverride_v1"

    /// Microphone input gain — linear multiplier (1.0×–4.0×) applied
    /// to the captured PCM samples before they're uploaded to the
    /// provider. Default 1.0 (no boost). Useful for soft-spoken
    /// users, mounted-on-belt mic positions, or distant speakers.
    ///
    /// Stored in UserDefaults so a meeting can resume the user's
    /// last-set gain without re-tweaking. Updates flow through to
    /// `audioService.setInputGain(...)` on every change.
    @Published var microphoneGain: Float {
        didSet {
            let clamped = min(max(microphoneGain, 1.0), 4.0)
            if abs(clamped - microphoneGain) > 0.001 {
                // Re-assign clamped value — guard against the
                // didSet recursing infinitely by checking the
                // numeric delta inside the guard.
                microphoneGain = clamped
                return
            }
            UserDefaults.standard.set(microphoneGain, forKey: Self.microphoneGainKey)
            audioService.setInputGain(microphoneGain)
        }
    }
    static let microphoneGainKey = "audio.microphoneGain_v1"

    /// Section 1 (Phase 3) — explicit input source preference.
    /// Default `.automatic` preserves the existing behaviour for
    /// upgrading installs; new users get the same default until
    /// they hit a noticeable problem and check Settings.
    @Published var audioInputPreference: AudioInputPreference {
        didSet {
            guard oldValue != audioInputPreference else { return }
            UserDefaults.standard.set(audioInputPreference.rawValue, forKey: Self.audioInputPreferenceKey)
            audioService.setInputPreference(audioInputPreference)
            recordDiagnostic(
                category: "audio",
                message: "Input preference → \(audioInputPreference.displayName)"
            )
        }
    }
    static let audioInputPreferenceKey = "audio.inputSourcePreference_v1"
    /// One-shot migration flag — set to `true` the first time the
    /// new default of `.iPhoneMic` is applied (either to a fresh
    /// install or to an existing user still on the original
    /// `.automatic` default). Once set, we no longer auto-promote;
    /// any subsequent change is owned by the user.
    static let inputPreferenceDefaultMigratedKey = "audio.inputSourcePreference_defaultMigratedToIPhoneMic_v1"

    /// Section 1.1 (Phase 3) — output-route preference. Sister to
    /// `audioInputPreference`, but the default is `.automatic` for
    /// most users; the historical pain point was input routing,
    /// not output.
    @Published var audioOutputPreference: AudioOutputPreference {
        didSet {
            guard oldValue != audioOutputPreference else { return }
            UserDefaults.standard.set(audioOutputPreference.rawValue, forKey: Self.audioOutputPreferenceKey)
            audioService.setOutputPreference(audioOutputPreference)
            recordDiagnostic(
                category: "audio",
                message: "Output preference → \(audioOutputPreference.displayName)"
            )
        }
    }
    static let audioOutputPreferenceKey = "audio.outputPreference_v1"

    /// Settings UI proxy — returns the live AVAudioSession state for
    /// the Active Audio Route disclosure (Section 1.3, Phase 3).
    /// Hands through to AudioCaptureService rather than duplicating
    /// the snapshot logic in two places.
    func activeRouteSnapshot() -> AudioCaptureService.ActiveRouteSnapshot {
        audioService.activeRouteSnapshot()
    }

    /// Does the given provider participate in the current active
    /// pipeline? Drives the "Active" badge in the Providers list.
    ///
    /// Normally this is just `activeProviderID == provider`, but in
    /// Hybrid Mode (iFLYTEK IAT STT + OpenAI gpt-4o-mini MT) BOTH
    /// providers are actively in use simultaneously — the user
    /// should see both badged in the Settings list so they know
    /// where their costs and quotas are flowing.
    func isProviderActive(_ provider: RealtimeProviderID) -> Bool {
        if activeProviderID == provider { return true }
        // Hybrid Mode lights up the secondary provider too. The
        // Hybrid MT call uses `gpt-4o-mini` (chat completions),
        // which is the SAME model OpenAI Cheap uses for its MT
        // step — NOT the `gpt-realtime-translate` model that
        // OpenAI Realtime is built on. So the badge belongs on
        // `.openAITranscribe` (OpenAI Cheap), not `.openAI`.
        if activeProviderID == .iflytek
            && HybridModeSettings.useOpenAIMT
            && provider == .openAITranscribe {
            return true
        }
        return false
    }

    /// Currently active pipeline preset, derived from the live
    /// (activeProviderID, meetingProfileEnabled) tuple. The UI
    /// reads this for the "which preset card is selected" state
    /// in Settings → AI Providers, and the header shows its
    /// `displayName` so the user sees "Meeting Mode (ZH→EN
    /// Optimal)" instead of "OpenAI Cheap" when Meeting Mode is
    /// engaged.
    var currentPipelinePreset: PipelinePreset {
        PipelinePreset.from(
            providerID: activeProviderID,
            hybridOn: HybridModeSettings.meetingProfileEnabled
        )
    }

    /// Apply a preset selection in one transaction — sets the
    /// active provider AND flips the meeting-profile / legacy
    /// hybrid flags. Used by the "Pipeline Presets" cards in
    /// Settings; consumers should prefer this over flipping the
    /// underlying knobs by hand so they can't drift out of sync.
    @MainActor
    func selectPipelinePreset(_ preset: PipelinePreset) {
        // Apply flag state BEFORE provider switch — services read
        // the flag at session-open time, so we want them to see
        // the correct value on their next connect.
        if HybridModeSettings.meetingProfileEnabled != preset.meetingProfile {
            HybridModeSettings.meetingProfileEnabled = preset.meetingProfile
        }
        // Legacy iFLYTEK xftrans→OpenAI flag: clear when leaving
        // the (now-retired) iFLYTEK-backed Hybrid; users who
        // manually picked iFLYTEK + the legacy toggle in Settings
        // are unaffected because that path doesn't go through
        // selectPipelinePreset.
        if preset != .iflytekStandalone && HybridModeSettings.useOpenAIMT != preset.hybridFlag {
            HybridModeSettings.useOpenAIMT = preset.hybridFlag
        }
        if activeProviderID != preset.primaryProvider {
            activeProviderID = preset.primaryProvider
        }
        recordDiagnostic(
            category: "pipeline",
            message: "Preset → \(preset.displayName) (provider=\(preset.primaryProvider.rawValue), meetingProfile=\(preset.meetingProfile))"
        )
    }

    /// Short caption explaining why a provider is in the active set
    /// when it isn't the primary `activeProviderID`. Returns nil for
    /// the primary provider (the default case) and for inactive
    /// providers.
    func activeReason(for provider: RealtimeProviderID) -> String? {
        guard isProviderActive(provider) else { return nil }
        if provider == activeProviderID { return nil }
        // Currently the only multi-provider configuration is Hybrid
        // Mode (iFLYTEK STT + OpenAI Cheap MT). Expand this switch
        // as additional multi-provider modes ship.
        if activeProviderID == .iflytek
            && HybridModeSettings.useOpenAIMT
            && provider == .openAITranscribe {
            return "Hybrid MT"
        }
        return nil
    }

    // MARK: - Appearance — color scheme override

    /// Light / Dark / System selector backing the Settings →
    /// Appearance picker. Drives `.preferredColorScheme(...)` at the
    /// root scene via `colorSchemeOverride`.
    @Published var colorSchemePreference: ColorSchemePreference {
        didSet {
            guard oldValue != colorSchemePreference else { return }
            UserDefaults.standard.set(colorSchemePreference.rawValue, forKey: Self.colorSchemePreferenceKey)
            recordDiagnostic(
                category: "ui",
                message: "Color scheme → \(colorSchemePreference.displayName)"
            )
        }
    }
    static let colorSchemePreferenceKey = "app.colorSchemePreference_v1"

    /// Translated form of `colorSchemePreference` ready for the
    /// SwiftUI `.preferredColorScheme(_:)` modifier.
    ///   * `.system` → `nil` (let the system decide).
    ///   * `.light`  → `.light`.
    ///   * `.dark`   → `.dark`.
    var colorSchemeOverride: ColorScheme? {
        switch colorSchemePreference {
        case .system: return nil
        case .light:  return .light
        case .dark:   return .dark
        }
    }

    // MARK: - Language lock (Section 5, Phase 3) — stored property

    /// Timestamp until which the committed source language is
    /// "sticky" — within this window, switching to ANOTHER language
    /// in the same script family (zh↔ja, zh↔ko) requires 2× the
    /// normal hysteresis count. See the detection handler in the
    /// OpenAIRealtimeServiceDelegate extension for the actual gate
    /// logic; the related type-level constants live on the
    /// extension since Swift permits `static let` in extensions but
    /// not stored instance state.
    ///
    /// Stored here in the main class body because Swift forbids
    /// stored instance properties in extensions ("Extensions must
    /// not contain stored properties").
    fileprivate var languageLockExpiresAt: Date?

    // MARK: - Transcript export (Section 11)

    /// Plain-text representation of the current live transcript.
    /// Two columns interleaved by segment: source on the left,
    /// translation on the right (joined by " → "). Suitable for
    /// Copy to Clipboard or quick paste into any app.
    var currentTranscriptAsPlainText: String {
        let inputSegments = liveTranscript.segments
        let outputSegments = outputTranscript.segments
        // Pair by index — if one stream has more segments than the
        // other (drift), the shorter one renders an empty cell.
        let pairCount = max(inputSegments.count, outputSegments.count)
        guard pairCount > 0 else { return "" }
        var lines: [String] = []
        for index in 0..<pairCount {
            let source = index < inputSegments.count ? inputSegments[index].text : ""
            let target = index < outputSegments.count ? outputSegments[index].text : ""
            if source.isEmpty && target.isEmpty { continue }
            lines.append("\(source) → \(target)")
        }
        return lines.joined(separator: "\n")
    }

    /// Markdown-formatted transcript. Adds a title and source /
    /// translation column headers — suitable for paste into Notes,
    /// Bear, Obsidian, GitHub issues, etc.
    var currentTranscriptAsMarkdown: String {
        let timestamp = ISO8601DateFormatter.string(from: Date(),
                                                    timeZone: .current,
                                                    formatOptions: [.withInternetDateTime])
        let plain = currentTranscriptAsPlainText
        guard !plain.isEmpty else {
            return "# SpeechKey Transcript\n\n_Empty — start recording to populate._\n"
        }
        var out = "# SpeechKey Transcript\n\n"
        out += "_Generated: \(timestamp) · Provider: \(activeProviderID.displayName)_\n\n"
        out += "| Source | Translation |\n| --- | --- |\n"
        for line in plain.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: " → ")
            let source = parts.first ?? ""
            let target = parts.dropFirst().joined(separator: " → ")
            out += "| \(source.replacingOccurrences(of: "|", with: "\\|")) | \(target.replacingOccurrences(of: "|", with: "\\|")) |\n"
        }
        return out
    }

    /// Apply the spec's "First Translation Defaults" — Auto Detect
    /// input (provider-side language detection stays on), English
    /// output, audio off, OpenAI as the active provider.
    ///
    /// Called from the onboarding's First-Translation step when the
    /// user taps "Use these defaults". Idempotent — replacing
    /// existing values is fine, the user has just finished setup
    /// and explicitly opted in.
    func applyFirstTranslationDefaults() {
        // Output language → English. The provider-side
        // language-detection on the input side stays on by default
        // (it's controlled by the realtime provider's session
        // params, not by a view-model flag we'd override here).
        selectedOutputLanguageID = TranslationLanguage.english.id

        // Audio off — the spec is explicit. Reduces first-run
        // surprise (TTS playing through speaker into mic) and the
        // user can flip it on with the new header pill once
        // headphones are connected.
        isAudioEnabled = false

        // Default translator: OpenAI Realtime if a key is configured,
        // otherwise leave the currently selected provider alone
        // (avoids switching to an unconfigured backend just because
        // it's the spec default — would re-trigger the auth-error
        // banner on the very first session).
        let hasOpenAIKey = KeychainHelper.shared.getAPIKey(for: .openAI)?.isEmpty == false
        if hasOpenAIKey, activeProviderID != .openAI {
            activeProviderID = .openAI
        }

        recordDiagnostic(
            category: "onboarding",
            message: "First-translation defaults applied (output=en, audio=off, provider=\(activeProviderID.rawValue))"
        )
    }

    private func currentSessionSnapshot(updatedAt: Date = Date()) -> RealtimeSessionSnapshot {
        RealtimeSessionSnapshot(
            id: currentSnapshotID,
            updatedAt: updatedAt,
            startedAt: currentSessionStartDate,
            isRecording: recordingState == .recording,
            inputLanguageDescription: "Multilingual",
            outputLanguageCode: selectedOutputLanguage.realtimeCode,
            spokenInput: liveTranscript.fullText,
            pinyinInput: pinyinText,
            translation: outputTranscript.fullText,
            health: connectionHealth
        )
    }

    // MARK: - Apple Watch sync

    /// Build a `WatchStateSnapshot` from current view-model state and
    /// hand it to `WatchSyncService`. The service itself debounces
    /// (~4 pushes/sec) and dedupes against the last sent payload, so
    /// this is safe to call from any hot path. The `liveTranscript`
    /// and `outputTranscript` accessors here return the most recent
    /// finalised segment via `lastRenderedLine` — that's what the
    /// watch UI shows. Anything older lives on the phone, where
    /// there's room for a real scrollable transcript.
    private func pushWatchSnapshotIfNeeded() {
        // `lastRenderedLine` is `String?` (nil until the first segment
        // commits). The watch snapshot wire-format uses non-optional
        // strings — empty means "nothing to show yet" — so coalesce
        // here rather than thread Optional through the WCSession
        // dictionary path.
        let snapshot = WatchStateSnapshot(
            latestInputSegment:  liveTranscript.lastRenderedLine ?? "",
            latestOutputSegment: outputTranscript.lastRenderedLine ?? "",
            isRecording:         recordingState == .recording,
            activeProviderName:  activeProviderID.displayName,
            connectionStatus:    connectionStatusText,
            connectionColorTag:  watchConnectionColorTag()
        )
        WatchSyncService.shared.push(snapshot: snapshot)
    }

    /// Translate the SwiftUI-only `connectionStatusColor` into a
    /// string tag the watch can interpret on its own side. We don't
    /// send `Color` directly because it isn't plist-serializable
    /// (and the watch resolves its own colour scheme anyway).
    private func watchConnectionColorTag() -> String {
        switch apiConnectionState {
        case .connected:
            return "ok"
        case .connecting, .reconnecting:
            return "warning"
        case .invalidAPIKey, .serverUnreachable, .error:
            return "error"
        case .idle, .disconnected:
            return "neutral"
        }
    }

    private func restoreSessionSnapshotIfUseful() async {
        guard let snapshot = await diagnosticsStore.loadSnapshot() else { return }
        guard Date().timeIntervalSince(snapshot.updatedAt) < Constants.Lifecycle.snapshotRestoreMaxAgeSeconds else { return }
        guard !snapshot.spokenInput.isEmpty || !snapshot.translation.isEmpty else { return }

        currentSnapshotID = snapshot.id
        var input = LiveTranscript()
        input.append(snapshot.spokenInput)
        input.sealStreaming()
        liveTranscript = input

        var output = LiveTranscript()
        output.append(snapshot.translation)
        output.sealStreaming()
        outputTranscript = output

        pinyinText = snapshot.pinyinInput
        recordDiagnostic(category: "snapshot", message: "Restored recent session snapshot")
    }

    private func recordDiagnostic(category: String, message: String, severity: String = "info") {
        diagnosticsStore.append(
            category: category,
            severity: severity,
            sessionID: currentSnapshotID,
            message: message,
            connectionState: apiConnectionState,
            health: connectionHealth
        )
    }

    // MARK: - Drift detection

    private func resetDriftCounters() {
        driftWindowStart = Date()
        driftInputChars = 0
        driftOutputChars = 0
    }

    private func accumulateDrift(input: Int = 0, output: Int = 0) {
        let now = Date()
        if now.timeIntervalSince(driftWindowStart) > Constants.API.driftWindowSeconds {
            evaluateDriftAtEndOfWindow()
            resetDriftCounters()
        }
        driftInputChars += input
        driftOutputChars += output
    }

    private func evaluateDriftAtEndOfWindow() {
        // Skip windows where the user wasn't really speaking — too little
        // data to draw a conclusion.
        guard driftInputChars >= Constants.API.driftMinimumInputChars else { return }

        let ratio = Double(driftOutputChars) / Double(max(driftInputChars, 1))
        if ratio > Constants.API.driftOutputToInputRatio {
            recordDiagnostic(
                category: "drift",
                message: "Drift detected: \(driftOutputChars) output chars vs \(driftInputChars) input chars (ratio \(String(format: "%.1f", ratio))). Forcing session refresh.",
                severity: "warn"
            )
            activeRealtimeService.refreshSession(reason: "drift-detector (ratio=\(String(format: "%.1f", ratio)))")
            // After a session refresh, the service may legitimately
            // re-state the in-flight turn. Flush our per-provider
            // dedup history so we don't suppress that as a "duplicate".
            transcriptIngest.reset(provider: activeProviderID)
            errorMessage = "Translation context drift detected — session refreshed automatically."
        }
    }

    var diagnosticsReportMarkdown: String {
        diagnosticsStore.makeDebugReport(currentSnapshot: currentSessionSnapshot())
    }

    /// Recompute `isAPIKeyConfigured` for the currently active provider.
    /// Called from places that mutate the Keychain (provider key editor).
    func refreshAPIKeyConfiguredStatus() {
        if activeProviderID == .iflytek {
            // iFLYTEK needs all three credentials to count as "configured".
            isAPIKeyConfigured = KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        } else {
            let key = KeychainHelper.shared.getAPIKey(for: activeProviderID)
            isAPIKeyConfigured = key != nil && !(key?.isEmpty ?? true)
        }
        keychainKeyChangeCounter &+= 1
    }

    /// Push a freshly-saved API key into the matching provider's service.
    /// Called from the per-provider key editor in Settings.
    func configureProviderKey(_ apiKey: String, for provider: RealtimeProviderID) {
        switch provider {
        case .openAI:
            englishRealtimeService.configure(apiKey: apiKey)
            // Push to the cheap pipeline too — same key, shared slot.
            openAITranscribeService.configure(apiKey: apiKey)
        case .openAITranscribe:
            // User edited the key from the cheap-mode panel — keep both
            // services in sync since they share Keychain storage.
            openAITranscribeService.configure(apiKey: apiKey)
            englishRealtimeService.configure(apiKey: apiKey)
        case .gemini:
            geminiRealtimeService.configure(apiKey: apiKey)
        case .iflytek:
            // For iFLYTEK the single-key entry holds only the APIKey
            // component. The full triple is pushed via
            // `configureIFlytekCredentials(...)`. Stash it on the service
            // for completeness even though it won't connect alone.
            iflytekRealtimeService.configure(apiKey: apiKey)
        case .groq:
            groqRealtimeService.configure(apiKey: apiKey)
        case .qwen:
            qwenRealtimeService.configure(apiKey: apiKey)
        case .elevenLabs:
            // ElevenLabs has no live websocket — push the key into
            // SpeechOutputService so the next .elevenLabs synthesize
            // call uses it.
            pushElevenLabsConfigurationToSpeechService()
        case .miniMax:
            // Same as ElevenLabs — no websocket, just a REST client.
            // Push the latest bundle into SpeechOutputService so the
            // next .miniMax synthesize call uses it. The bundle helper
            // returns nil unless BOTH key and Group ID are saved; the
            // service then treats missing-credential as silent-skip.
            pushMiniMaxConfigurationToSpeechService()
        default:
            // Other providers don't have a service yet — key is just stored.
            break
        }
        // If the saved key belongs to the currently active provider, also
        // restart the connection so the new key takes effect immediately.
        if provider == activeProviderID {
            activeRealtimeService.disconnect()
            lifecycleCoordinator.bootstrap(reason: "provider-key-updated")
        }
    }

    /// Push freshly-saved iFLYTEK credentials (all three) into the
    /// service and reconnect if iFLYTEK is currently active. Called from
    /// the iFLYTEK-specific Settings panel after the user taps Save on
    /// the three-field editor.
    func configureIFlytekCredentials(appID: String, apiKey: String, apiSecret: String) {
        KeychainHelper.shared.saveIFlytekCredentials(
            appID: appID,
            apiKey: apiKey,
            apiSecret: apiSecret
        )
        iflytekRealtimeService.configureCredentials(
            appID: appID,
            apiKey: apiKey,
            apiSecret: apiSecret
        )
        refreshAPIKeyConfiguredStatus()
        if activeProviderID == .iflytek {
            iflytekRealtimeService.disconnect()
            lifecycleCoordinator.bootstrap(reason: "iflytek-credentials-updated")
        }
    }

    /// Delete iFLYTEK credentials and tear down the connection if
    /// iFLYTEK is active.
    func clearIFlytekCredentials() {
        KeychainHelper.shared.deleteIFlytekCredentials()
        refreshAPIKeyConfiguredStatus()
        if activeProviderID == .iflytek {
            iflytekRealtimeService.disconnect()
            apiConnectionState = .invalidAPIKey
            errorMessage = "No credentials configured for iFLYTEK Live. Add AppID, APIKey, and APISecret in Settings."
        }
    }

    /// Push freshly-saved MiniMax credentials into Keychain and
    /// SpeechOutputService. `groupID` is optional — pass an empty
    /// string or nil for newer MiniMax accounts where the dashboard
    /// only shows the API key. Called from the MiniMax Settings
    /// panel after Save. Unlike iFLYTEK, MiniMax has no live
    /// websocket — there's no service to reconnect, just a REST
    /// client. We just refresh the cached config so the next sentence
    /// uses the new credentials.
    func configureMiniMaxCredentials(apiKey: String, groupID: String?) {
        KeychainHelper.shared.saveMiniMaxCredentials(apiKey: apiKey, groupID: groupID)
        refreshAPIKeyConfiguredStatus()
        pushMiniMaxConfigurationToSpeechService()
    }

    /// Delete MiniMax credentials. Sibling of `clearIFlytekCredentials`.
    /// `recomputeEffectiveSpeechOutputMode` (via the push helper) will
    /// flip the runtime mode back to `.onDevice` if the user was on
    /// `.miniMax` and just blew the credentials away.
    func clearMiniMaxCredentials() {
        KeychainHelper.shared.deleteMiniMaxCredentials()
        refreshAPIKeyConfiguredStatus()
        pushMiniMaxConfigurationToSpeechService()
    }

    /// Drop all stored diagnostic events. Useful before running a fresh
    /// repro so the resulting debug report contains only relevant context.
    func resetDiagnosticsReport() {
        diagnosticsStore.clearEvents()
        recordDiagnostic(category: "diagnostics", message: "Report manually reset by user")
    }

    /// Called from `TranslationView.onAppear` so we eagerly re-open lazy-
    /// connect providers (iFLYTEK) after the user navigates back from
    /// Settings / Transcripts. iFLYTEK closes its IAT socket after ~10 s
    /// of silence, so by the time the user returns to the Translate view
    /// the connection has usually dropped — showing "Offline" in the UI
    /// feels broken even though the next Record tap would lazy-connect
    /// fine. Eagerly reconnecting gives the user the "Connected" status
    /// they expect.
    func ensureProviderConnectedIfNeeded() {
        // Only act when we have credentials and aren't already mid-action.
        guard isAPIKeyConfigured else { return }
        if recordingState == .recording || recordingState == .processing { return }

        switch apiConnectionState {
        case .idle, .disconnected:
            recordDiagnostic(category: "lifecycle",
                             message: "Re-opening provider connection on view return (\(activeProviderID.displayName))")
            lifecycleCoordinator.bootstrap(reason: "translate-view-return")
        case .connecting, .connected, .reconnecting:
            break   // Already in motion / live — nothing to do.
        case .invalidAPIKey, .serverUnreachable, .error:
            break   // Don't auto-retry from a hard error — surface the issue.
        }
    }

    // MARK: - Provider voice selection

    /// Currently selected voice ID for the given provider, falling back to
    /// the provider's `defaultVoiceID` if the user has never chosen one.
    func selectedVoiceID(for provider: RealtimeProviderID) -> String {
        // Validate the persisted ID against the provider's CURRENT
        // catalog. The voice list ships in code, so an app update
        // that revises the IDs (e.g. MiniMax's 'English_Calm_Woman'
        // → 'English_CalmWoman' rename after I shipped wrong IDs in
        // an earlier build) leaves users pointing at a now-invalid
        // entry. Without this fallback the broken pick survives
        // upgrades and produces silent 2054 "voice id not exist"
        // errors. Re-running through `defaultVoiceID` heals
        // automatically on the next call.
        let stored = providerVoices[provider.rawValue]
        if let id = stored, provider.availableVoices.contains(where: { $0.id == id }) {
            return id
        }
        return provider.defaultVoiceID
    }

    /// Update the voice selection for a provider. Persisting happens
    /// through `providerVoices.didSet`; the OpenAI service receives the
    /// new voice and applies it on the next session.update.
    func setVoiceID(_ voiceID: String, for provider: RealtimeProviderID) {
        providerVoices[provider.rawValue] = voiceID
        // Voice-engine selections (ElevenLabs, MiniMax) are consumed
        // by SpeechOutputService, not by any of the realtime
        // translator services — push the change down so the next
        // sentence synth uses the new voice immediately.
        switch provider {
        case .elevenLabs:
            pushElevenLabsConfigurationToSpeechService()
        case .miniMax:
            pushMiniMaxConfigurationToSpeechService()
        default:
            break
        }
    }

    /// Pull the latest ElevenLabs key + voice from Keychain / Voices
    /// dict and push them into SpeechOutputService. Call after key
    /// save/clear or voice change. Idempotent — `configureElevenLabs`
    /// is a plain setter, no network traffic.
    ///
    /// Also re-runs `recomputeEffectiveSpeechOutputMode` because the
    /// effective mode is gated on key presence (no key + ElevenLabs
    /// pref → fall back to .onDevice). Without this, a user who picks
    /// ElevenLabs in a provider's voice section BEFORE adding the key,
    /// then adds the key, would stay stuck hearing the iOS voice until
    /// they touched another setting.
    func pushElevenLabsConfigurationToSpeechService() {
        let key = KeychainHelper.shared.getAPIKey(for: .elevenLabs)
        let voiceID = selectedVoiceID(for: .elevenLabs)
        speechOutputService.configureElevenLabs(apiKey: key, voiceID: voiceID)
        recomputeEffectiveSpeechOutputMode()
    }

    /// Sibling of `pushElevenLabsConfigurationToSpeechService` for
    /// MiniMax. MiniMax needs THREE values (API key, Group ID, voice
    /// ID); we pull the bundle from KeychainHelper rather than the
    /// single-key path. Same idempotent + late-key-flip semantics.
    func pushMiniMaxConfigurationToSpeechService() {
        let bundle = KeychainHelper.shared.getMiniMaxCredentialsBundle()
        let voiceID = selectedVoiceID(for: .miniMax)
        speechOutputService.configureMiniMax(
            apiKey: bundle?.apiKey,
            groupID: bundle?.groupID,
            voiceID: voiceID
        )
        recomputeEffectiveSpeechOutputMode()
    }

    private func persistProviderVoices() {
        guard let data = try? JSONEncoder().encode(providerVoices) else { return }
        UserDefaults.standard.set(data, forKey: Self.providerVoicesKey)
    }

    private static func sessionTitle(from spokenInput: String, fallback: String) -> String {
        let source = spokenInput.isEmpty ? fallback : spokenInput
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Untitled Conversation" }
        return String(trimmed.prefix(48))
    }

    private func updateIdleTimer() {
        if case .recording = recordingState {
            setIdleTimerDisabled(true)
        } else {
            setIdleTimerDisabled(false)
        }
    }

    private func setIdleTimerDisabled(_ isDisabled: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = isDisabled
        #endif
    }

    private func updatePinyinFromInput() {
        pinyinText = Self.pinyin(from: liveTranscript.fullText)
    }

    private static func pinyin(from text: String) -> String {
        guard containsChineseCharacters(text) else { return "" }

        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        return (mutable as String)
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func containsChineseCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(Int(scalar.value))
        }
    }
}

// MARK: - Realtime service delegate

// The protocol is `@MainActor`, and the service emits delegate calls via
// `Task { @MainActor in ... }`, so by the time these methods run we're
// already inside MainActor's isolation domain. Methods can mutate
// @Published state directly — no extra Task hop, ~16 ms saved per delta
// on the way from network → screen.
extension TranslationViewModel: OpenAIRealtimeServiceDelegate {
    func realtimeService(_ service: any RealtimeTranslationProvider, didChangeConnectionState state: APIConnectionState) {
        guard service === activeRealtimeService else { return }
        apiConnectionState = state
        isConnected = state == .connected
        switch state {
        case .connecting, .reconnecting:
            lifecycleCoordinator.transitionTo(.serviceConnecting, reason: "provider-state-\(connectionStatusText)")
        case .connected:
            lifecycleCoordinator.transitionTo(.serviceReady, reason: "provider-state-connected")
        case .idle, .disconnected, .invalidAPIKey, .serverUnreachable, .error:
            lifecycleCoordinator.teardown(reason: "provider-state-\(connectionStatusText)")
        }
        recordDiagnostic(category: "connection", message: "Connection state changed to \(connectionStatusText)")
        persistSessionSnapshot(force: state != .connected)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didUpdateHealth health: RealtimeConnectionHealth) {
        guard service === activeRealtimeService else { return }
        connectionHealth = health
        recordDiagnostic(category: "health", message: health.lastEventDescription)
        persistSessionSnapshot()
    }

    func realtimeServiceDidConnect(_ service: any RealtimeTranslationProvider) {
        guard service === activeRealtimeService else { return }
        isEnglishConnected = true
        updateConnectionState()
        errorMessage = nil
        lifecycleCoordinator.transitionTo(.serviceReady, reason: "delegate-did-connect")
        recordDiagnostic(category: "connection", message: "[\(service.providerID.rawValue)] Realtime connected")

        if shouldStartAfterConnection {
            shouldStartAfterConnection = false
            startRecording()
        }
    }

    func realtimeServiceDidDisconnect(_ service: any RealtimeTranslationProvider, error: Error?) {
        guard service === activeRealtimeService else { return }
        isEnglishConnected = false
        updateConnectionState()
        shouldStartAfterConnection = false
        lifecycleCoordinator.teardown(reason: "delegate-did-disconnect")
        recordDiagnostic(category: "connection", message: "[\(service.providerID.rawValue)] Realtime disconnected")
        persistSessionSnapshot(force: true)
    }

    /// Provider has determined the source language of the latest
    /// utterance — either via server-side metadata (Whisper, future
    /// OpenAI session.input_transcript fields) or via the on-device
    /// NLLanguageRecognizer fallback in IFlytek. Drives the
    /// "Detected: X" indicator in the header.
    // MARK: - Phase 2 secondary translation (DE column)

    /// Phase 2 — the iFLYTEK Hybrid service emits a chained EN→DE
    /// translation after each successful ZH→EN. Land it in the
    /// meeting store's German column. The `segmentID` parameter is
    /// minted by the IST delegate inside the service and carried
    /// through the chained-MT call site, so DE rows correlate with
    /// the ZH/EN rows that share the same UUID.
    ///
    /// We accept only `.final` here — deltas are conservatively
    /// ignored until Phase 3 wires streaming UI for the DE column.
    func realtimeService(_ service: any RealtimeTranslationProvider,
                         didReceiveSecondaryTranslation text: String,
                         language: String,
                         phase: TranscriptEventPhase,
                         segmentID: UUID) {
        guard service === activeRealtimeService else { return }
        // Phase 2 ships German only — leave the door open for
        // future N-language fanout by switching on the language
        // tag instead of hard-coding.
        switch language.lowercased() {
        case "de", "de-de", "german":
            if phase == .final {
                meetingStore.appendGermanDelta(text)
                meetingStore.finalizeGermanSegment(segUUID: segmentID)
            } else {
                // Stream deltas into the buffer in case a future
                // UI revision wants to render them; harmless if
                // the buffer is never observed.
                meetingStore.appendGermanDelta(text)
            }
        default:
            // Unknown secondary language — record but don't crash.
            recordDiagnostic(
                category: "meeting",
                message: "Secondary translation in unsupported language '\(language)' (len=\(text.count)) — dropped."
            )
        }
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didDetectSourceLanguage code: String) {
        guard service === activeRealtimeService else { return }
        // Map normalized 2-letter code back to a TranslationLanguage.
        // Detection result "zh" maps to our `chinese`, "ja" to japanese,
        // etc. If we don't recognize the code, ignore silently —
        // showing "Detected: xx-YY" to a user isn't useful.
        let matching = TranslationLanguage.supported.first { lang in
            lang.realtimeCode == code || lang.id == code
        }
        guard let detected = matching else { return }

        // Hysteresis: a single detection in a different language ISN'T
        // enough to flip the header — the on-device detector can be
        // fooled by short snippets, mixed-language pauses, or names.
        // Require `sourceLanguageHysteresisThreshold` consecutive
        // detections of the SAME new language before promoting it.
        //
        // If the detection matches the currently-committed language,
        // we treat that as a vote of confidence and clear any
        // pending candidate. This prevents the situation where one
        // German snippet → one English snippet → one German snippet
        // would never accumulate to the threshold.
        if detected == lastDetectedSourceLanguage {
            pendingDetectedSourceLanguage = nil
            pendingDetectionCount = 0
            // Still push the language tag so transcript segments carry
            // the right flag — same as before this hysteresis change.
            liveTranscript.currentSourceLanguage = detected.id
            outputTranscript.currentSourceLanguage = detected.id
            return
        }

        // New candidate (or repeated candidate).
        if pendingDetectedSourceLanguage == detected {
            pendingDetectionCount += 1
        } else {
            pendingDetectedSourceLanguage = detected
            pendingDetectionCount = 1
        }

        // Section 5 (Phase 3) — apply CJK lock. If we're inside
        // the lock window AND both the committed and candidate
        // languages are CJK, double the threshold required to
        // flip. This is the primary fix for the zh→ko→zh wobble.
        let effectiveThreshold: Int = {
            let now = Date()
            if let expiry = languageLockExpiresAt,
               now < expiry,
               let committed = lastDetectedSourceLanguage,
               Self.cjkLanguageIDs.contains(committed.id),
               Self.cjkLanguageIDs.contains(detected.id) {
                return Self.sourceLanguageHysteresisThreshold * 2
            }
            return Self.sourceLanguageHysteresisThreshold
        }()

        if pendingDetectionCount >= effectiveThreshold {
            // Promote.
            lastDetectedSourceLanguage = detected
            languageLockExpiresAt = Date().addingTimeInterval(Self.languageLockSeconds)
            pendingDetectedSourceLanguage = nil
            pendingDetectionCount = 0
            recordDiagnostic(
                category: "language",
                message: "[\(service.providerID.rawValue)] Detected source language: \(detected.id) (after \(effectiveThreshold) consecutive hits; lock window \(Int(Self.languageLockSeconds))s)"
            )
            liveTranscript.currentSourceLanguage = detected.id
            outputTranscript.currentSourceLanguage = detected.id
        } else {
            // Still pending — log so diagnostics show the vote count
            // without flipping the UI yet.
            recordDiagnostic(
                category: "language",
                message: "[\(service.providerID.rawValue)] Candidate source language: \(detected.id) (\(pendingDetectionCount)/\(effectiveThreshold))"
            )
        }
    }

    /// Number of consecutive detections of the same NEW language
    /// required before we update the `lastDetectedSourceLanguage`
    /// indicator. 2 is the sweet spot in field testing: too low (1)
    /// flickered on names + brief mixed-language interjections; too
    /// high (3+) felt sluggish when the speaker actually switched
    /// languages mid-conversation.
    private static let sourceLanguageHysteresisThreshold = 2

    // Section 5 (Phase 3) — CJK language lock.
    //
    // Background: on short utterances the on-device language
    // detector confuses Chinese / Korean / Japanese (they share
    // Han characters in ~70% of common text). The 2-hit hysteresis
    // above was sometimes satisfied by genuine zh + a misclassified
    // ko + another ko, producing the "zh → ko → zh" UI flicker
    // reported in field testing.
    //
    // The lock keeps the committed source language sticky for
    // `languageLockSeconds` after detection — during that window,
    // switching to ANOTHER language in the same script family
    // requires 2× the normal hysteresis hits. Cross-script
    // switches (zh → en) still flip at the normal threshold,
    // because a Latin alphabet detection is essentially never a
    // false-positive over a CJK speaker.
    // NOTE: `languageLockExpiresAt` (the *stored* property) lives on
    // the main class — see TranslationViewModel body. Swift does not
    // allow stored properties in extensions. The two type-level
    // constants below ARE allowed (they're stored on the metatype).
    fileprivate static let languageLockSeconds: TimeInterval = 60
    fileprivate static let cjkLanguageIDs: Set<String> = ["zh", "ja", "ko"]

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String) {
        realtimeService(service, didReceiveOutputTranscript: text, phase: .delta)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String, phase: TranscriptEventPhase) {
        realtimeService(service, didReceiveOutputTranscript: text, phase: phase, sessionID: service.sessionIdentity)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputTranscript text: String, phase: TranscriptEventPhase, sessionID: UUID) {
        guard service === activeRealtimeService else { return }
        guard sessionID == service.sessionIdentity else {
            recordDiagnostic(
                category: "dedup",
                message: "Ignoring stale output event (\(service.providerID.rawValue), session=\(sessionID.uuidString.prefix(8)))"
            )
            return
        }
        // Hard cutoff for post-stop deltas. `stopRecording()` seals the
        // current streaming buffer into a final segment but does NOT
        // close the realtime socket (we keep it warm for the next
        // session). The server therefore continues to flush any
        // in-flight deltas it had queued before our `stopCapture`
        // call. Those deltas land in a *fresh* streaming buffer and
        // visually duplicate the segment we just sealed —
        // `collapseAdjacentRepetitions` can't catch the case because
        // each individual delta is genuinely new text against an
        // empty streaming buffer (no in-buffer repetition to detect).
        // Drop them at the delegate boundary instead.
        guard case .recording = recordingState else {
            recordDiagnostic(
                category: "dedup",
                message: "Ignoring post-stop output (\(service.providerID.rawValue), state=\(recordingState)): \(text.prefix(60))"
            )
            return
        }
        // Centralized dedup. Skips appends that look like reconnect-
        // replays, session-rotation echoes, or cross-provider stale
        // callbacks. Service-internal dedup ALSO still runs as belt-
        // and-braces; that's intentional redundancy in a transcript
        // pipeline where double-appends are catastrophically visible.
        if phase == .delta {
            guard transcriptIngest.shouldAccept(text,
                                                provider: service.providerID,
                                                role: .output) else {
                recordDiagnostic(
                    category: "dedup",
                    message: "Dropped duplicate output (\(service.providerID.rawValue)): \(text.prefix(60))"
                )
                return
            }
        }
        translationActivityState = .translating
        let didChange = transcriptCoordinator.ingest(
            text: text,
            role: .output,
            phase: phase,
            provider: service.providerID,
            sessionID: sessionID,
            into: &outputTranscript
        )
        if didChange {
            accumulateDrift(output: text.count)
            persistSessionSnapshot()
        }
        // Route the new transcript into the speech-output pipeline
        // (iOS voice OR ElevenLabs — both buffer to sentence boundaries
        // internally). `enqueue` itself is a no-op when neither mode
        // applies, so the surrounding guard just skips the method call
        // for the common ".off"/".serverStreaming" cases.
        //
        // Phase selection is per-provider: streaming providers (OpenAI
        // Realtime, Qwen, Gemini, Groq SSE, OpenAI Transcribe) deliver
        // speakable tokens as `.delta` and we ignore the trailing
        // `.final` (which would double-speak). Non-streaming pipelines
        // (iFLYTEK xftrans, Anthropic scaffold) deliver the whole
        // sentence as `.final` only; routing `.delta` there was the
        // root cause of the iFLYTEK silent-audio bug.
        //
        // We do this AFTER the dedup guard above so duplicates aren't
        // spoken twice, and AFTER ingest so the text the user sees and
        // hears are produced from the same accepted stream.
        let speakablePhase = service.providerID.speakableTranscriptPhase
        // `wantsAudio` decides whether the speech-output pipeline
        // should consume this delta/final. Must mirror every "speech
        // engine" enum case in SpeechOutputMode — leaving one out
        // here was the bug behind the silent MiniMax integration:
        // the mode resolved to `.miniMax`, but this gate didn't
        // recognise the case so `enqueue` was never called and the
        // diagnostic log showed zero `[tts]` and `[minimax]` events
        // for the actual synthesis path (only the initial
        // `configureMiniMax` line).
        let wantsAudio = speechOutputMode.usesOnDeviceTTS
                      || speechOutputMode.usesElevenLabs
                      || speechOutputMode.usesMiniMax
        if didChange, phase == speakablePhase, wantsAudio {
            recordDiagnostic(
                category: "tts",
                message: "Enqueue speech (\(service.providerID.rawValue), phase=\(phase), mode=\(speechOutputMode.rawValue), len=\(text.count))"
            )
            speechOutputService.enqueue(text)
        } else if didChange, wantsAudio, phase == .final,
                  service.providerID.speakableTranscriptPhase == .delta {
            // Trailing `.final` from a streaming provider — expected;
            // we already spoke the deltas. Record once so the
            // diagnostic log shows we deliberately skipped the final
            // (rather than the path being silently broken).
            recordDiagnostic(
                category: "tts",
                message: "Skipped trailing final for \(service.providerID.rawValue) — already spoke deltas (len=\(text.count))"
            )
        }
        // Mirror the new transcript to the watch. The push helper
        // debounces (250 ms) and dedupes, so calling on every accepted
        // delta is cheap — only the latest finalised line actually
        // crosses the WCSession wire.
        if didChange {
            pushWatchSnapshotIfNeeded()
        }

        // Phase 2 — populate the Meeting store's English column.
        // Only iFLYTEK Hybrid drives the 3-column meeting view; other
        // providers don't have a ZH source segment to correlate
        // against. We use `pendingMeetingSegmentID` set by the
        // matching ZH-final handler so the EN segment carries the
        // same UUID as its Chinese source.
        //
        // Phase 2 only commits FINAL EN segments to the store —
        // streaming deltas can be wired in Phase 3 when the UI is
        // ready to render them. The store's `appendEnglishDelta`
        // buffer + `finalizeEnglishSegment` API still gets us a
        // one-shot final by appending the whole text into the
        // empty streaming buffer and finalising immediately.
        if phase == .final, service.providerID == .iflytek, didChange {
            let segUUID = pendingMeetingSegmentID ?? UUID()
            meetingStore.appendEnglishDelta(text)
            meetingStore.finalizeEnglishSegment(segUUID: segUUID)
            // Don't clear pendingMeetingSegmentID yet — the chained
            // DE translation arrives later via didReceiveSecondaryTranslation
            // and is correlated via its own `segmentID` parameter
            // (carried explicitly through the chained-MT call site
            // in IFlytekRealtimeService).
        }
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveOutputAudio data: Data) {
        guard service === activeRealtimeService else { return }
        // `enqueueRealtimeAudio` is itself a no-op when the user has
        // selected a non-`.serverStreaming` mode, so this is safe to
        // call unconditionally. We still flip the activity state so
        // the waveform indicates "speaking" while provider audio is
        // in-flight. ElevenLabs mode discards provider audio (see
        // SpeechOutputService.enqueueRealtimeAudio) — driving the
        // .speaking state off `wantsProviderNativeAudio` keeps the
        // waveform from blinking "speaking" for audio we throw away.
        if speechOutputMode.wantsProviderNativeAudio {
            translationActivityState = .speaking
        }
        speechOutputService.enqueueRealtimeAudio(data)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String) {
        realtimeService(service, didReceiveInputTranscript: text, phase: .delta)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String, phase: TranscriptEventPhase) {
        realtimeService(service, didReceiveInputTranscript: text, phase: phase, sessionID: service.sessionIdentity)
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didReceiveInputTranscript text: String, phase: TranscriptEventPhase, sessionID: UUID) {
        guard service === activeRealtimeService else { return }
        guard sessionID == service.sessionIdentity else {
            recordDiagnostic(
                category: "dedup",
                message: "Ignoring stale input event (\(service.providerID.rawValue), session=\(sessionID.uuidString.prefix(8)))"
            )
            return
        }
        // Mirror the post-stop guard from the output path. In-flight
        // input-transcription deltas can land after `stopRecording()`
        // sealed the live buffer and would otherwise duplicate the
        // just-sealed input segment.
        guard case .recording = recordingState else {
            recordDiagnostic(
                category: "dedup",
                message: "Ignoring post-stop input (\(service.providerID.rawValue), state=\(recordingState)): \(text.prefix(60))"
            )
            return
        }
        if phase == .delta {
            guard transcriptIngest.shouldAccept(text,
                                                provider: service.providerID,
                                                role: .input) else {
                recordDiagnostic(
                    category: "dedup",
                    message: "Dropped duplicate input (\(service.providerID.rawValue)): \(text.prefix(60))"
                )
                return
            }
        }
        let didChange = transcriptCoordinator.ingest(
            text: text,
            role: .input,
            phase: phase,
            provider: service.providerID,
            sessionID: sessionID,
            into: &liveTranscript
        )
        if didChange {
            updatePinyinFromInput()
            accumulateDrift(input: text.count)
            persistSessionSnapshot()
            // Same rationale as in the output path — keep the watch
            // mirror current. Debounce + dedup in the sync service
            // means high-frequency input deltas collapse into one
            // push per ~250 ms.
            pushWatchSnapshotIfNeeded()
        }

        // Phase 5C — populate the Meeting store's Chinese column.
        // Two cases now that IST runs with `dwa=wpgs`:
        //   * `phase == .delta` — IST is mid-segment. Mirror the
        //     consolidated partial into `zhStreaming` so the UI
        //     can show recognition forming live (italic / grey
        //     bubble in MeetingTranscriptView).
        //   * `phase == .final` — IST has locked the segment.
        //     Append it to `zhSegments`, clear the streaming
        //     buffer, and stamp `pendingMeetingSegmentID` for
        //     EN-side correlation as before.
        if service.providerID == .iflytek {
            switch phase {
            case .delta, .partial:
                // wpgs sends consolidated partials — `.partial` is
                // semantically a "here's the whole current partial,
                // replace what you have", while `.delta` accumulates.
                // Either way our store has `setChineseStreaming` do
                // a wholesale replace; the IST service already
                // collapsed the apd/rpl ops upstream.
                meetingStore.setChineseStreaming(text)
            case .final:
                let segUUID = UUID()
                pendingMeetingSegmentID = segUUID
                meetingStore.appendChineseSegment(text: text, segUUID: segUUID)
            }
        }
    }

    func realtimeService(_ service: any RealtimeTranslationProvider, didEncounterError error: AppError) {
        errorMessage = error.localizedDescription
        translationActivityState = .error
        shouldStartAfterConnection = false
        recordDiagnostic(category: "error", message: error.localizedDescription)
        persistSessionSnapshot(force: true)

        // Section 6 — Reconnect gate. Translate the raw error to a
        // FriendlyError; if the category is non-recoverable
        // (invalidAPIKey, insufficientQuota, billingRequired,
        // modelNotAvailable), halt the reconnect loop AND the
        // microphone capture. This prevents the "endless reconnect
        // every 30 s" behaviour reported when a user's OpenAI
        // project ran out of credits — the previous behaviour
        // burned CPU and kept the API key rate-limited from the
        // rejection flood.
        let friendly = ErrorTranslator.translate(
            error,
            providerLabel: activeProviderID.displayName
        )
        if !friendly.isRecoverable {
            recordDiagnostic(
                category: "error",
                message: "Non-recoverable error (\(friendly.category.rawValue)) — halting reconnect + capture for \(service.providerID.rawValue)"
            )
            apiConnectionState = .invalidAPIKey  // forces UI into auth-failed state
            recordingState = .idle
            liveAudio.reset()
            audioService.stopCapture()
            activeRealtimeService.disconnect()
            return
        }

        if case .webSocketDisconnected = error {
            recordingState = .idle
            liveAudio.reset()
            audioService.stopCapture()
        }
    }
}

// MARK: - Haptics

private enum Haptics {
    enum Style {
        case medium
        case light
        case rigid
    }

    @MainActor
    static func impact(_ style: Style) {
        #if os(iOS)
        let feedbackStyle: UIImpactFeedbackGenerator.FeedbackStyle
        switch style {
        case .medium:
            feedbackStyle = .medium
        case .light:
            feedbackStyle = .light
        case .rigid:
            feedbackStyle = .rigid
        }
        UIImpactFeedbackGenerator(style: feedbackStyle).impactOccurred()
        #endif
    }
}
