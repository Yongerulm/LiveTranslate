import Foundation
import Combine

/// Which DashScope DC the Qwen service talks to. DashScope is bound to
/// the workspace REGION of the API key — a key created in a "China
/// (Beijing)" Bailian workspace only authenticates against
/// `dashscope.aliyuncs.com`, while a key from a non-China workspace
/// (Singapore, US-East, etc.) authenticates against `dashscope-intl.
/// aliyuncs.com`. Mixing them produces HTTP 401.
///
/// We default to `.international` because the Singapore POP is
/// reachable from anywhere in the world. Users physically in mainland
/// China who couldn't (or didn't want to) create an international
/// workspace can switch to `.china` and have the app talk to the
/// Beijing DC directly — no VPN needed since their network is already
/// inside the Great Firewall.
enum QwenRegion: String, Codable, CaseIterable, Identifiable {
    case international
    case china

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .international: return "International (Singapore)"
        case .china:         return "China (Beijing)"
        }
    }

    /// Short caption shown under the picker so the user can pick the
    /// right one without flipping back to the DashScope console.
    var description: String {
        switch self {
        case .international:
            return "Use for keys created in Singapore / US / EU workspaces on bailian.console.alibabacloud.com."
        case .china:
            return "Use for keys created in a China (Beijing/Hangzhou/etc.) workspace. Recommended only if you're physically in mainland China — otherwise the China DC is often unreachable."
        }
    }

    var endpointBaseURL: String {
        switch self {
        case .international: return Constants.API.qwenIntlBaseURL
        case .china:         return Constants.API.qwenChinaBaseURL
        }
    }
}

/// Realtime translation against Alibaba's `qwen3-livetranslate-flash-realtime`
/// model on DashScope.
///
/// Architecturally this sits in the same bucket as `OpenAIRealtimeService`:
/// one WebSocket carries mic-audio in, the model streams back translated
/// text (`response.audio_transcript.text`) plus 24 kHz PCM audio
/// (`response.audio.delta`) for spoken output. Source-language text is
/// also streamed back when the optional ASR co-model
/// (`qwen3-asr-flash-realtime`) is enabled — we always enable it so the
/// "what was said" column in the UI stays populated.
///
/// Why not just adapt the existing `OpenAIRealtimeService`?
///   * Different session.update schema. OpenAI Realtime uses
///     `audio.output.language` + a strict system prompt; Qwen uses
///     `translation.language` + `voice` + `input_audio_format` /
///     `output_audio_format`.
///   * Different event names. Output text/audio events differ. The
///     OpenAI translations endpoint also has quirky "session.update
///     silently rejects unknown fields" behaviour we don't want to drag
///     in.
///   * Carrying over the OpenAI-specific anti-loop / drift machinery
///     would add noise without any of it being needed for Qwen.
///
/// Self-contained for the same reason the other provider services are:
/// review and field-debugging is easier when each provider's quirks
/// stay in one file.
final class QwenRealtimeService: NSObject, RealtimeTranslationProvider {

    let providerID: RealtimeProviderID = .qwen

    // MARK: - Public surface

    weak var delegate: RealtimeTranslationDelegate?
    private(set) var targetLanguageCode: String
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

    /// Switching the target language requires a session refresh — the
    /// Qwen server doesn't accept a second `session.update` once a
    /// response is in flight without losing intermediate audio. Cleanest
    /// is to drop the queue + reconnect, identical to how OpenAI
    /// Realtime handles the same case.
    func updateTargetLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.targetLanguageCode != code
            self.targetLanguageCode = code
            if didChange, case .connected = self.phase {
                self.audioQueue.removeAll(keepingCapacity: true)
                self.record("Target language changed → session refresh")
                self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
            }
        }
    }

    /// Source-language hint. Qwen autodetects, but feeding the hint
    /// when the user has explicitly set one shortens the first-token
    /// time by skipping detection.
    func updateSourceLanguage(_ code: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.sourceLanguageCode != code
            self.sourceLanguageCode = code
            // No reconnect needed if not connected yet; the new value
            // goes out with the next session.update.
            if didChange, case .connected = self.phase {
                self.record("Source language hint changed to \(code) — will apply on next session refresh")
            }
        }
    }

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

    func setChinaNetworkModeEnabled(_ isEnabled: Bool) {
        serialQueue.async { [weak self] in
            self?.chinaNetworkModeEnabled = isEnabled
            // Intentionally no reconnect — see `endpointURLString()` for
            // why Qwen ignores this flag.
        }
    }

    /// Switch which DashScope region the service authenticates against.
    /// Triggers a reconnect when called while connected so the new
    /// endpoint takes effect immediately — otherwise the user would
    /// see the old region's connection state until next manual restart.
    func setRegion(_ region: QwenRegion) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let didChange = self.region != region
            self.region = region
            if didChange, case .connected = self.phase {
                self.record("Region changed to \(region.rawValue) → reconnect to \(self.endpointURLString())")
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

    func refreshSession(reason: String) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.record("Force-refreshing Qwen session: \(reason)")
            self.audioQueue.removeAll(keepingCapacity: true)
            self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
        }
    }

    /// Free-form diagnostics surfaced into the app's debug report.
    let diagnosticSubject = PassthroughSubject<String, Never>()

    // MARK: - Internal state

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
    }

    private enum TeardownIntent {
        case userInitiated
        case recoverable(DisconnectReason)
    }

    private var phase: Phase = .idle
    private var apiKey: String?
    private var sourceLanguageCode: String = "auto"
    private var outputVoice: String = Constants.API.qwenDefaultVoice
    private var chinaNetworkModeEnabled = false
    /// Which DashScope DC we talk to. Set via `setRegion(_:)` from the
    /// ViewModel. See `QwenRegion` docs for the why.
    private var region: QwenRegion = .international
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
    private var consecutiveHeartbeatFailures = 0

    private var nextAudioSequence = 0
    private var audioQueue: [BufferedAudioChunk] = []
    private var droppedAudioChunks = 0
    private var sentAudioChunks = 0
    private var receivedOutputAudioChunks = 0
    private var receivedTranscriptDeltas = 0
    private var isDrainingAudioQueue = false
    private var lastAudioSentAt = Date.distantPast
    private var sessionStartedAt: Date?

    // Throttle health publishes — without this every audio chunk
    // invalidates the SwiftUI view tree at high rate. 2 Hz is plenty
    // for the "live" feel without flicker.
    private var lastPublishedHealthAt = Date.distantPast
    private let healthPublishMinIntervalSeconds: TimeInterval = 0.5

    // Dedup for cosmetic re-emits (Qwen occasionally sends the same
    // delta twice during reconnect-window seams).
    private var recentOutputDeltas: [(text: String, at: Date)] = []
    private var recentInputDeltas: [(text: String, at: Date)] = []
    private let dedupWindowSeconds: TimeInterval = 1.5
    private let dedupBufferSize = 8

    // Per-response accumulators for prefix-stripping. The DashScope
    // realtime endpoint sends `response.audio_transcript.text` events
    // as a CUMULATIVE running text (each event carries the entire
    // sentence-so-far), not as incremental deltas — the doc string
    // "incremental update" is misleading. Without prefix-stripping
    // the UI receives ever-growing duplicates: event1="hello",
    // event2="hello world" → screen shows "hellohello world".
    //
    // We track the most-recent emitted prefix per response and only
    // forward the genuinely new suffix on each event. The `done`
    // event then carries the same full text we've already streamed,
    // so we suppress its re-emission via the `didEmit…` flags.
    //
    // Reset on `response.created` (new response begins) and
    // `response.done` (current one ends) AND on every connect /
    // teardown so cross-session state doesn't leak.
    private var currentResponseAccumulatedOutput: String = ""
    private var currentResponseAccumulatedInput:  String = ""
    private var didEmitOutputForCurrentResponse: Bool = false
    private var didEmitInputForCurrentResponse:  Bool = false

    private let serialQueue = DispatchQueue(label: "com.speechkey.qwen")
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.speechkey.qwen.delegate"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    // MARK: - Endpoint

    /// Build the WebSocket URL for the currently-selected `region`. The
    /// DashScope API key is bound to the workspace's region — a Beijing
    /// key fails with HTTP 401 against the Singapore POP and vice
    /// versa — so the user picks the region explicitly in
    /// `ProviderSetupSheet` and we honour it here.
    ///
    /// Historical note: we used to hard-code `qwenIntlBaseURL` because
    /// the international POP is reachable from anywhere AND the same
    /// key worked. The second part turned out to be wrong: keys are
    /// region-scoped at the auth layer. Users with a Beijing workspace
    /// who couldn't create an international one needed the China DC.
    /// Hence this picker. The global `chinaNetworkModeEnabled` flag is
    /// still ignored — it's meant for iFLYTEK, where the China and
    /// global consoles issue genuinely different credentials.
    private func endpointURLString() -> String {
        return "\(region.endpointBaseURL)?model=\(Constants.API.qwenLiveTranslateModel)"
    }

    // MARK: - Connect lifecycle

    private func beginConnectOnQueue(isReconnect: Bool) {
        guard let apiKey = self.apiKey, !apiKey.isEmpty else {
            emit(state: .invalidAPIKey)
            emit(error: .apiKeyMissing)
            return
        }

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

        // Cancel any pending work from a previous attempt.
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil

        // Fully tear down any leftover socket — never reuse old URLSession.
        webSocketTask?.cancel(with: .abnormalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil

        // Drop any in-flight audio chunks — handing leftover audio to a
        // fresh session corrupts its initial conversation context.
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
        // Fresh socket — wipe per-response prefix-stripping state so
        // no in-flight accumulator from the previous session leaks
        // into the first event of the new one.
        resetPerResponseAccumulatorsOnQueue()

        let urlString = endpointURLString()
        record("Opening Qwen websocket → \(urlString) (attempt \(reconnectAttempts), generation \(generation))")

        if reconnectAttempts == 0 {
            emit(state: .connecting)
        } else {
            emit(state: .reconnecting(attempt: reconnectAttempts))
        }
        publishHealth(quality: reconnectAttempts == 0 ? .degraded : .reconnecting, event: "Connecting", force: true)

        guard let url = URL(string: urlString) else {
            phase = .disconnected(reason: .socketClosed)
            emit(state: .serverUnreachable)
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = Constants.API.qwenConnectionTimeoutSeconds
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        // Some Alibaba edge nodes have been observed to reject requests
        // with no User-Agent header at all (returning a TCP RST that
        // surfaces as a connect timeout on the client). Explicit UA
        // matches what their own SDK sends and side-steps that bucket.
        request.setValue("SpeechKey-iOS/1.0 (Qwen3-LiveTranslate Realtime)", forHTTPHeaderField: "User-Agent")

        let session = URLSession(configuration: .default, delegate: self, delegateQueue: delegateQueue)
        urlSession = session
        webSocketTask = session.webSocketTask(with: request)
        webSocketTask?.resume()

        // Per-attempt timeout. Without this a hung handshake leaves the
        // UI stuck on "Connecting…" forever.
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
        serialQueue.asyncAfter(deadline: .now() + Constants.API.qwenConnectionTimeoutSeconds, execute: timeoutItem)
    }

    private func teardownOnQueue(intent: TeardownIntent, error: Error?) {
        pendingReconnectWorkItem?.cancel()
        pendingReconnectWorkItem = nil
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil
        heartbeatWorkItem?.cancel()
        heartbeatWorkItem = nil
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
            // The specific error (apiKeyRejected with server detail,
            // or the connect-time apiKeyMissing) has already been
            // emitted by the caller that triggered the teardown. Just
            // re-publish the state so the UI's connection badge stays
            // on "Invalid API Key" — but do NOT re-emit a generic
            // `apiKeyMissing` error here. That used to clobber the
            // user-helpful "OpenAI rejected the key: …" banner with a
            // generic "API key not configured" one ~10 ms later.
            emit(state: .invalidAPIKey)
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

    /// session.update payload. Carries every per-session knob the model
    /// needs in one shot — Qwen acknowledges with `session.updated`,
    /// after which audio can flow.
    ///
    /// Fields explained:
    ///   * `modalities: ["text","audio"]` — we always want both text
    ///     (for the UI transcript) and audio (for in-app playback).
    ///     Even in iOS-Voice mode we still consume the text and let
    ///     SpeechOutputService discard the audio bytes; flipping
    ///     modalities at runtime would require a reconnect.
    ///   * `voice` — Cherry by default. Picked per-user in Settings.
    ///   * `input_audio_format / output_audio_format` — both pcm. Input
    ///     is 16 kHz mono (matches our mic capture), output is 24 kHz
    ///     mono (matches OpenAI Realtime, so SpeechOutputService plays
    ///     it unchanged).
    ///   * `translation.language` — target language code.
    ///   * `input_audio_transcription.model` — the ASR co-model. With
    ///     it set, the server also streams back recognized source-
    ///     language text via `conversation.item.input_audio_transcription.*`
    ///     so the UI can show "what was heard" alongside the translation.
    ///     `language` is omitted when the user picked auto-detect.
    private func sendSessionUpdateOnQueue() {
        var session: [String: Any] = [
            "modalities": ["text", "audio"],
            "voice": outputVoice,
            "input_audio_format": "pcm",
            "output_audio_format": "pcm",
            "translation": [
                "language": targetLanguageCode
            ]
        ]

        var transcription: [String: Any] = [
            "model": Constants.API.qwenSourceASRModel
        ]
        if sourceLanguageCode != "auto" && !sourceLanguageCode.isEmpty {
            transcription["language"] = sourceLanguageCode
        }
        session["input_audio_transcription"] = transcription

        let event: [String: Any] = [
            "event_id": "evt_\(UUID().uuidString)",
            "type": "session.update",
            "session": session
        ]
        sendEventOnQueue(event)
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

        switch type {
        case "session.created":
            // Socket up. Push our session config; the server replies
            // with session.updated which we treat as "fully ready".
            record("Qwen session.created — sending session.update")
            sendSessionUpdateOnQueue()

        case "session.updated":
            handleSessionReady()

        // ---- Translation output ----

        // Translated text from the model. Documented as "incremental",
        // but the server actually sends CUMULATIVE text on each event
        // (the full sentence-so-far). We strip the already-emitted
        // prefix so the UI only receives the genuinely new suffix.
        case "response.audio_transcript.text",
             "response.text.delta":
            let incoming = (json["delta"] as? String)
                ?? (json["text"] as? String)
                ?? ""
            if let suffix = newSuffix(incoming, since: &currentResponseAccumulatedOutput),
               !suffix.isEmpty,
               !isDuplicateOutputDelta(suffix) {
                didEmitOutputForCurrentResponse = true
                receivedTranscriptDeltas += 1
                publishHealth(quality: connectionQualityOnQueue(), event: "Output transcript")
                emit(outputTranscript: suffix, phase: .delta)
            }

        case "response.audio_transcript.done",
             "response.text.done":
            // The `done` event carries the SAME full text we already
            // streamed via the `text` events. Re-emitting it would
            // append the whole sentence a second time. Suppress when
            // we've already streamed anything for this response; emit
            // only in the degenerate case where `done` arrives with
            // no preceding text event (text-only short replies).
            let full = (json["transcript"] as? String) ?? (json["text"] as? String) ?? ""
            if !didEmitOutputForCurrentResponse,
               !full.isEmpty,
               !isDuplicateOutputDelta(full) {
                receivedTranscriptDeltas += 1
                publishHealth(quality: connectionQualityOnQueue(), event: "Output transcript final")
                emit(outputTranscript: full, phase: .final)
            } else {
                // Diagnostic — confirms the suppression is taking
                // effect during user-visible duplications.
                #if DEBUG
                record("Suppressed audio_transcript.done re-emission (already streamed \(currentResponseAccumulatedOutput.count) chars)")
                #endif
            }

        // Streaming translated audio chunks — 24 kHz PCM16 mono,
        // base64-encoded. Forward as-is; SpeechOutputService plays them
        // at the right sample rate (matches OpenAI Realtime output).
        case "response.audio.delta":
            if let delta = json["delta"] as? String,
               let audioData = Data(base64Encoded: delta),
               !audioData.isEmpty {
                receivedOutputAudioChunks += 1
                publishHealth(quality: connectionQualityOnQueue(), event: "Output audio")
                emit(outputAudio: audioData)
            }

        case "response.audio.done":
            #if DEBUG
            record("Qwen response.audio.done")
            #endif

        // ---- Source-language transcription (ASR co-model) ----
        //
        // Streamed back when we set `input_audio_transcription.model`
        // in session.update. Lets the UI fill in the "spoken (source)"
        // column. The event name has shifted between previews of the
        // model; handle both legacy and current.

        case "conversation.item.input_audio_transcription.text",
             "conversation.item.input_audio_transcription.delta":
            // Same cumulative-vs-incremental ambiguity as the output
            // path — apply prefix-stripping for safety so the input
            // transcript column doesn't double up.
            let incoming = (json["delta"] as? String)
                ?? (json["stash"] as? String)
                ?? (json["text"] as? String)
                ?? ""
            if let suffix = newSuffix(incoming, since: &currentResponseAccumulatedInput),
               !suffix.isEmpty,
               !isDuplicateInputDelta(suffix) {
                didEmitInputForCurrentResponse = true
                publishHealth(quality: connectionQualityOnQueue(), event: "Input transcript")
                emit(inputTranscript: suffix, phase: .delta)
                if let detected = LanguageDetector.detect(suffix) {
                    emit(detectedSourceLanguage: detected)
                }
            }

        case "conversation.item.input_audio_transcription.completed":
            let full = (json["transcript"] as? String) ?? ""
            if !didEmitInputForCurrentResponse,
               !full.isEmpty,
               !isDuplicateInputDelta(full) {
                publishHealth(quality: connectionQualityOnQueue(), event: "Input transcript final")
                emit(inputTranscript: full, phase: .final)
                if let detected = LanguageDetector.detect(full) {
                    emit(detectedSourceLanguage: detected)
                }
            }

        // ---- Lifecycle events ----
        //
        // `response.created` marks the start of a new translation
        // response — reset the per-response accumulators so the next
        // sentence is prefix-stripped against an empty baseline (not
        // against the previous response's text).
        case "response.created":
            resetPerResponseAccumulatorsOnQueue()
            #if DEBUG
            record("Qwen lifecycle event: \(type ?? "?")")
            #endif

        case "response.output_item.added",
             "response.content_part.added",
             "response.content_part.done",
             "response.output_item.done":
            #if DEBUG
            record("Qwen lifecycle event: \(type ?? "?")")
            #endif

        case "response.done":
            // Round complete. The `usage` object here is the per-round
            // token accounting; we surface it into diagnostics so the
            // user can see Qwen's billing footprint live.
            if let response = json["response"] as? [String: Any],
               let usage = response["usage"] as? [String: Any] {
                record("Qwen response.done usage=\(usage)")
            }
            publishHealth(quality: connectionQualityOnQueue(), event: "Response complete")
            // Wipe per-response state so the NEXT response starts with
            // a clean prefix-stripping baseline.
            resetPerResponseAccumulatorsOnQueue()

        case "error":
            if let errorData = json["error"] as? [String: Any],
               let message = errorData["message"] as? String {
                handleServerErrorOnQueue(message: message, raw: errorData)
            }

        case .some(let unknown):
            #if DEBUG
            record("Unhandled Qwen event: \(unknown)")
            #endif
        default:
            break
        }
    }

    /// Mirror of the OpenAI-side classifier. Qwen returns auth errors
    /// as `error` events with messages like "Invalid API-Key" or
    /// "Unauthorized"; rate-limits and schema warnings are recoverable.
    private func handleServerErrorOnQueue(message: String, raw: [String: Any]) {
        record("Qwen API error: \(message)")
        let normalized = message.lowercased()
        let errorCode = (raw["code"] as? String)?.lowercased() ?? ""

        if normalized.contains("api key")
            || normalized.contains("api-key")
            || normalized.contains("invalid key")
            || normalized.contains("unauthorized")
            || normalized.contains("authentication")
            || errorCode.contains("invalid_api_key")
            || errorCode.contains("unauthorized") {
            emit(state: .invalidAPIKey)
            emit(error: .apiKeyRejected(
                provider: "Qwen3.5-LiveTranslate",
                serverDetail: message
            ))
            teardownOnQueue(intent: .recoverable(.invalidAPIKey), error: AppError.apiKeyMissing)
            return
        }

        // Anything else (rate-limit nag, schema warning, transient
        // backend hiccup) is recoverable. Surface in diagnostics but
        // don't flip the connection badge — audio is still flowing.
        publishHealth(quality: connectionQualityOnQueue(), event: "Server warning: \(message.prefix(80))")
    }

    private func handleSessionReady() {
        guard !hasHandledSessionReady else {
            record("Duplicate session.updated ignored")
            return
        }
        hasHandledSessionReady = true
        pendingTimeoutWorkItem?.cancel()
        pendingTimeoutWorkItem = nil

        phase = .connected
        reconnectAttempts = 0
        consecutiveHeartbeatFailures = 0
        sessionStartedAt = Date()
        record("Qwen session configured (target=\(targetLanguageCode), voice=\(outputVoice))")
        publishHealth(quality: .good, event: "Connected", force: true)
        startHeartbeatOnQueue()
        drainAudioQueueOnQueue()
        emit(state: .connected)
        emit(didConnect: ())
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
            publishHealth(
                quality: phase == .connected ? connectionQualityOnQueue() : .reconnecting,
                event: "Buffering audio"
            )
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
        let event: [String: Any] = [
            "event_id": "evt_\(UUID().uuidString)",
            "type": "input_audio_buffer.append",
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

        // Use the WebSocket-level ping frame (RFC 6455 control frame).
        // If a middlebox strips it but we've seen recent inbound traffic,
        // that still counts as alive (same fallback as OpenAI service).
        webSocketTask.sendPing { [weak self] error in
            guard let self = self else { return }
            self.serialQueue.async {
                guard self.heartbeatGeneration == generation else { return }

                let timeSinceLastInbound = Date().timeIntervalSince(self.lastMessageAt)
                let sawRecentInbound = timeSinceLastInbound < Constants.API.heartbeatTimeoutSeconds

                if let error = error {
                    if sawRecentInbound {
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
                let waitingForResponse = hasRecentAudioWithoutServerActivity
                    && Date().timeIntervalSince(self.lastAudioSentAt) > Constants.API.frozenSessionTimeoutSeconds

                if self.consecutiveHeartbeatFailures >= Constants.API.heartbeatFailureThreshold
                    || waitingForResponse {
                    self.record("Heartbeat: forcing reconnect (failures=\(self.consecutiveHeartbeatFailures), waiting=\(waitingForResponse))")
                    self.teardownOnQueue(intent: .recoverable(.heartbeatLost), error: nil)
                    return
                }

                self.scheduleHeartbeatOnQueue(generation: generation)
            }
        }
    }

    // MARK: - Cumulative-text prefix stripping

    /// Given an `incoming` text from a streaming event AND the running
    /// `accumulated` text we've already emitted for this response,
    /// return the genuinely new SUFFIX (or nil if there's nothing new
    /// or the incoming is malformed). Updates `accumulated` to reflect
    /// what's been emitted.
    ///
    /// Three cases:
    ///   1. `incoming` STARTS WITH `accumulated` → server is sending
    ///      cumulative text. Return the suffix; advance accumulator.
    ///   2. `accumulated` STARTS WITH `incoming` → server is replaying
    ///      already-seen content (mid-response retry). Return nil.
    ///   3. Otherwise → server is sending true incremental deltas (or
    ///      the response was reset). Treat `incoming` as the new
    ///      chunk and append to accumulator.
    private func newSuffix(_ incoming: String, since accumulated: inout String) -> String? {
        guard !incoming.isEmpty else { return nil }
        if accumulated.isEmpty {
            accumulated = incoming
            return incoming
        }
        if incoming == accumulated {
            return nil
        }
        if incoming.hasPrefix(accumulated) {
            let suffix = String(incoming.dropFirst(accumulated.count))
            accumulated = incoming
            return suffix.isEmpty ? nil : suffix
        }
        if accumulated.hasPrefix(incoming) {
            // Server re-sent an earlier prefix; nothing genuinely new.
            return nil
        }
        // Unrelated content (server reset mid-response or true delta
        // path). Append and emit as-is.
        accumulated.append(incoming)
        return incoming
    }

    /// Reset all per-response accumulators. Called on
    /// `response.created` (new response begins), `response.done`
    /// (current response ends), and during teardown so cross-session
    /// state doesn't leak.
    private func resetPerResponseAccumulatorsOnQueue() {
        currentResponseAccumulatedOutput.removeAll(keepingCapacity: true)
        currentResponseAccumulatedInput.removeAll(keepingCapacity: true)
        didEmitOutputForCurrentResponse = false
        didEmitInputForCurrentResponse = false
    }

    // MARK: - Duplicate-delta suppression
    //
    // Same shape as OpenAI's dedup ring buffer — Qwen has been observed
    // to re-emit the tail of the previous response when a brand-new
    // sentence starts. Cheap normalized comparison catches it before it
    // hits the UI.

    private func isDuplicateOutputDelta(_ text: String) -> Bool {
        return registerDelta(text, in: &recentOutputDeltas)
    }

    private func isDuplicateInputDelta(_ text: String) -> Bool {
        return registerDelta(text, in: &recentInputDeltas)
    }

    private func registerDelta(_ text: String, in buffer: inout [(text: String, at: Date)]) -> Bool {
        let now = Date()
        let cutoff = now.addingTimeInterval(-dedupWindowSeconds)
        buffer.removeAll { $0.at < cutoff }

        let normalized = Self.normalizeForDedup(text)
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

    private static func normalizeForDedup(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.trimmingCharacters(in: .punctuationCharacters)
        return stripped.lowercased()
    }

    // MARK: - Health + diagnostics

    private func connectionQualityOnQueue() -> ConnectionQuality {
        if reconnectAttempts > 0 { return .reconnecting }
        if let ms = latestLatencyMs, ms > 800 {
            return .degraded
        }
        return .good
    }

    private func publishHealth(quality: ConnectionQuality, event: String, force: Bool = false) {
        if !force {
            let now = Date()
            if now.timeIntervalSince(lastPublishedHealthAt) < healthPublishMinIntervalSeconds {
                return
            }
            lastPublishedHealthAt = now
        }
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
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.delegate?.realtimeService(self, didUpdateHealth: health)
        }
    }

    private func record(_ message: String) {
        diagnosticSubject.send(message)
    }

    // MARK: - Emit helpers (shape matches other providers)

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
}

// MARK: - Audio buffer struct
//
// Duplicated (private) from OpenAIRealtimeService.swift so the new
// service is self-contained. Keeping each provider's audio queue
// independent avoids one provider's quirks bleeding into another's
// dedup / expiration logic.
private struct BufferedAudioChunk {
    let sequence: Int
    let createdAt: Date
    let data: Data
}

// MARK: - URLSessionWebSocketDelegate

extension QwenRealtimeService: URLSessionWebSocketDelegate {

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        // Socket open — start receiving. Real "we're configured and
        // ready" is signaled by `session.updated` from the server, not
        // by didOpen.
        serialQueue.async { [weak self] in
            self?.record("Qwen websocket didOpen (protocol=\(`protocol` ?? "none"))")
            self?.receiveMessageOnQueue()
        }
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "(no reason payload)"
            self.record("Qwen websocket closed code=\(closeCode.rawValue) reason=\(reasonText)")
            switch self.phase {
            case .connected, .connecting:
                self.teardownOnQueue(intent: .recoverable(.socketClosed), error: nil)
            case .idle, .disconnected:
                break
            }
        }
    }

    /// `URLSessionTaskDelegate` hook — fires whenever the task ends,
    /// successfully OR with an error. For a WebSocket that never even
    /// completed the upgrade handshake, `didCloseWith` is NOT called;
    /// the task just errors out here. Without this hook we'd only see
    /// our own connection-timeout DispatchWorkItem fire, with no clue
    /// about the underlying cause (DNS? TCP refused? TLS? HTTP 401?
    /// ATS block?).
    ///
    /// We log:
    ///   * NSError domain + code (e.g. NSURLErrorDomain -1009 = no
    ///     internet, -1003 = host not found, -1004 = cannot connect to
    ///     host, -1200 = TLS failure, -1001 = request timeout)
    ///   * Localized description
    ///   * HTTP response status code if any (a 401/403 from DashScope
    ///     surfaces as a "Permission denied" task error, not as a WS
    ///     close)
    ///
    /// We also remap auth-style errors to `.invalidAPIKey` so the UI
    /// shows the right thing instead of an endless reconnect loop.
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            // Best-effort grab of any HTTP response the upgrade attempt
            // produced — if DashScope returned 401 / 403 / 5xx instead
            // of upgrading, that response is hung off the task.
            let statusCode = (task.response as? HTTPURLResponse)?.statusCode

            if let error = error as NSError? {
                let domain = error.domain
                let code = error.code
                let desc = error.localizedDescription
                self.record("Qwen task didComplete with error: \(domain) code=\(code) \"\(desc)\"\(statusCode.map { " httpStatus=\($0)" } ?? "")")

                // Classify HTTP 401/403 (auth failures from the server)
                // OR known URLError codes that map to auth as invalid
                // API key — saves the user from a fruitless reconnect
                // loop. Surface the provider name + any underlying
                // reason so the user knows it's a DashScope key issue,
                // not an OpenAI one (the previous generic message was
                // misleading on this front).
                let isAuthError = statusCode == 401
                    || statusCode == 403
                    || (domain == NSURLErrorDomain && code == NSURLErrorUserAuthenticationRequired)
                if isAuthError {
                    let detail: String? = {
                        if let status = statusCode {
                            return "HTTP \(status) from DashScope"
                        }
                        return desc.isEmpty ? nil : desc
                    }()
                    self.emit(state: .invalidAPIKey)
                    self.emit(error: .apiKeyRejected(
                        provider: "Qwen3.5-LiveTranslate",
                        serverDetail: detail
                    ))
                    self.teardownOnQueue(intent: .recoverable(.invalidAPIKey), error: error)
                    return
                }

                // Special-case the most common no-network / wrong-URL
                // codes with a friendlier diagnostic message before the
                // reconnect kicks in. The actual teardown happens via
                // the normal recoverable path so backoff still rules.
                if domain == NSURLErrorDomain {
                    switch code {
                    case NSURLErrorCannotFindHost:
                        self.record("→ DNS lookup failed for the Qwen endpoint. Check internet / DNS.")
                    case NSURLErrorCannotConnectToHost:
                        self.record("→ TCP connect refused/blocked. Network is up but the host is unreachable (firewall, VPN, GFW egress).")
                    case NSURLErrorSecureConnectionFailed,
                         NSURLErrorServerCertificateUntrusted,
                         NSURLErrorClientCertificateRejected:
                        self.record("→ TLS handshake failed. Check date/time on device and ATS settings.")
                    case NSURLErrorTimedOut:
                        self.record("→ Underlying URLSession timed out (separately from our 12 s app-level timeout).")
                    case NSURLErrorNotConnectedToInternet:
                        self.record("→ No internet connection.")
                    default:
                        break
                    }
                }
            } else if let statusCode = statusCode {
                // No NSError, but task ended — rare, but it can happen
                // when the server cleanly hung up before WS upgrade.
                self.record("Qwen task didComplete cleanly with httpStatus=\(statusCode)")
            }
        }
    }
}
