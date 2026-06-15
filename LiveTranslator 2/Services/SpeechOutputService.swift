import Accelerate
import AVFoundation
import Foundation

/// Plays back translated audio (either streaming PCM from the realtime API or
/// synthesized speech as a fallback). The playback engine is owned here, but
/// crucially we *do not* take ownership of `AVAudioSession.setActive` ourselves
/// — that's `AudioCaptureService`'s job. We just attach our player to
/// whichever session is already active.
@MainActor
final class SpeechOutputService: NSObject {
    static let shared = SpeechOutputService()

    /// Active speech-output mode. Setting this property is idempotent for
    /// the same value, but a transition tears down any in-flight playback
    /// in the previous mode so we don't mix server-streamed audio with
    /// on-device TTS or carry a dangling utterance into "off".
    var mode: SpeechOutputMode = .onDevice {
        didSet {
            guard oldValue != mode else { return }
            // Always halt anything currently playing — the previous mode's
            // queue is no longer meaningful.
            stop()
            // The server-audio engine is only needed in .serverStreaming
            // and .elevenLabs (both stream 24 kHz PCM). Free it for
            // the other modes so it doesn't sit there holding a render
            // thread.
            if !mode.usesServerAudio {
                shutdownEngine()
            }
        }
    }

    var voiceIdentifier = TranslationLanguage.english.speechVoiceIdentifier
    var previewPhrase = TranslationLanguage.english.testPhrase

    /// ElevenLabs credentials + voice. Set from the view model whenever
    /// the user changes the ElevenLabs key in Settings or picks a
    /// different voice in the provider detail page. Stored locally so
    /// the per-sentence synthesize calls don't have to round-trip
    /// through the view model again.
    private var elevenLabsAPIKey: String?
    private var elevenLabsVoiceID: String?
    /// FIFO queue of pending sentences awaiting synthesis. We process
    /// strictly one at a time — the previous design used cancel-and-
    /// replace, which killed sentence 1 mid-HTTP-call as soon as
    /// sentence 2 arrived, so the user heard nothing until sentence
    /// 2 came in. With this queue every sentence gets its full
    /// ~500 ms synthesize round-trip and plays in conversation order.
    private var elevenLabsQueue: [String] = []
    /// Currently-running synthesis task. Used for mode-change /
    /// stop() cancellation. We do NOT cancel it just because a new
    /// sentence arrives — that's what the queue is for.
    private var elevenLabsActiveTask: Task<Void, Never>?

    /// MiniMax credentials + voice. Same shape as the ElevenLabs
    /// triplet (key, optional ID, queue, active task) but with an
    /// extra GroupID — MiniMax's API requires both an API key (Bearer
    /// auth) and a Group ID (query parameter, for billing
    /// attribution). Missing either credential means "no MiniMax
    /// synthesis"; the runtime falls back to iOS voice in that case.
    private var miniMaxAPIKey: String?
    private var miniMaxGroupID: String?
    private var miniMaxVoiceID: String?
    private var miniMaxQueue: [String] = []
    private var miniMaxActiveTask: Task<Void, Never>?

    private lazy var synthesizer: AVSpeechSynthesizer = {
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        return synthesizer
    }()
    private let realtimeAudioEngine = AVAudioEngine()
    private let realtimeAudioPlayer = AVAudioPlayerNode()
    /// Optional because `AVAudioFormat(commonFormat:…)` can theoretically
    /// fail on devices with unusual audio routing or after an OS update
    /// that changes valid (sample-rate, channel) combinations. We
    /// degrade gracefully: speech-output features become no-ops and a
    /// diagnostic is recorded, instead of hard-crashing the app on
    /// what's a rare edge case for users we can't reach via TestFlight.
    private lazy var realtimeAudioFormat: AVAudioFormat? = {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Constants.Audio.sampleRate,
            channels: Constants.Audio.channelCount,
            interleaved: false
        )
        if format == nil {
            // No diagnostics store available from this Singleton without
            // injection — fall back to NSLog, which still surfaces in
            // device console logs and avoids crashing the app.
            NSLog("[SpeechKey] Could not create realtime audio output format; speech playback disabled.")
        }
        return format
    }()
    private var isRealtimeAudioEngineConfigured = false
    /// Phase 9N — dedicated route-keep-alive player. Separate from
    /// `realtimeAudioPlayer` because we need its format to match
    /// the HARDWARE output (typically 48 kHz stereo float32 — what
    /// Bluetooth A2DP expects) instead of the realtime PCM format
    /// (24 kHz mono). Mixing 24 kHz mono on a node before A2DP
    /// commits forces iOS to delay route selection while the
    /// mixer figures out resampling, by which time iOS has
    /// already fallen back to the built-in receiver.
    ///
    /// This player runs a looping silent buffer at hardware
    /// format starting at recording-time. Its samples flow
    /// through the mixer continuously, signalling "active
    /// output" to iOS' routing layer, which lets A2DP commit
    /// cleanly to AirPods.
    private let routeKeepAlivePlayer = AVAudioPlayerNode()
    private var isRouteKeepAliveAttached = false
    private var pendingText = ""
    private var flushTask: Task<Void, Never>?
    /// Outstanding buffer count, used to keep the playback queue bounded.
    private var inFlightBufferCount = 0
    /// Counter for buffers we had to drop due to back-pressure. Lets the
    /// diagnostics report show whether the user is hitting the cap, which
    /// usually means text and audio drift apart on a slow network.
    private var droppedBufferCount = 0

    /// Closure invoked for noteworthy ElevenLabs lifecycle events
    /// (mode-active-but-key-missing, voice-missing, HTTP-success,
    /// HTTP-failure, etc). Wired to `TranslationViewModel.recordDiagnostic`
    /// so the events land in the user's Diagnostics export — without
    /// this hook every ElevenLabs problem disappeared into NSLog and
    /// users could only report "no sound" with no debuggable signal.
    /// Optional so unit tests don't have to inject anything.
    var elevenLabsDiagnosticLogger: ((String) -> Void)?

    /// Sibling diagnostic logger for MiniMax. Same semantics as
    /// `elevenLabsDiagnosticLogger`; isolated per-engine so a single
    /// diagnostic export can distinguish ElevenLabs vs MiniMax events
    /// at a glance.
    var miniMaxDiagnosticLogger: ((String) -> Void)?

    /// Notification observer token for route changes. Kept so the
    /// observer can be torn down cleanly; we don't actually deinit
    /// the singleton in production but holding the token is the
    /// idiomatic shape.
    private var routeChangeObserver: NSObjectProtocol?

    /// Whether the current audio output route is "external" — i.e.
    /// anything other than the built-in phone speaker / earpiece.
    /// Cached so we don't query AVAudioSession on every chunk.
    /// Updated on every `AVAudioSession.routeChangeNotification`.
    private(set) var isExternalOutputActive: Bool = false

    /// Callback fired whenever `isExternalOutputActive` flips. The
    /// view model wires this to update an `@Published` flag the UI
    /// can observe (e.g. to show a "Connect headphones" hint when
    /// audio is enabled but the only output is the built-in
    /// speaker).
    var onExternalOutputAvailabilityChanged: ((Bool) -> Void)?

    /// Counter of audio chunks we silently dropped because the
    /// current route is the built-in speaker. Logged via the
    /// diagnostic loggers so the user can see in the export that
    /// we're deliberately holding audio back, not silently failing.
    private var droppedSpeakerChunkCount: Int = 0

    private override init() {
        super.init()
        // Seed the cached state with the current route. Then watch
        // for changes so user actions (plugging headphones in/out,
        // pairing AirPods, etc.) flip the gate without requiring
        // an app re-launch.
        isExternalOutputActive = Self.currentRouteIsExternal()
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleRouteChange()
            }
        }
    }

    /// Phase 9P — was named "isExternal" historically because the
    /// gate originally suppressed audio whenever the only output was
    /// the phone speaker, on the assumption that translation playback
    /// is "headphones only" use. That assumption breaks the obvious
    /// case where a user without headphones starts a recording and
    /// expects the translation to come out loud. The built-in
    /// speaker IS a valid playback destination — we have
    /// `setVoiceProcessingEnabled(true)` providing AEC, so the
    /// feedback-into-mic worry is mostly absorbed.
    ///
    /// The function name is preserved for now to avoid a broad
    /// rename — semantically it returns "is the audio
    /// destination audible enough to bother playing TTS through".
    /// The ONLY destination we still consider unusable is the
    /// `builtInReceiver` (the call-earpiece at the top of the
    /// phone) — its output level is too low for translation
    /// playback at arm's length.
    ///
    /// Headphones / AirPods / Bluetooth / AirPlay / USB DAC / car
    /// audio / HDMI / built-in speaker → "playable" (returns true).
    /// builtInReceiver / empty route → "not playable" (returns false).
    nonisolated static func currentRouteIsExternal() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard !outputs.isEmpty else { return false }
        return outputs.allSatisfy { output in
            output.portType != .builtInReceiver
        }
    }

    /// Called on the main actor when the audio route changes (or
    /// once at init to seed). Re-evaluates `isExternalOutputActive`
    /// and notifies the view model so the UI hint stays in sync.
    @MainActor
    private func handleRouteChange() {
        let updated = Self.currentRouteIsExternal()
        guard updated != isExternalOutputActive else { return }
        isExternalOutputActive = updated
        onExternalOutputAvailabilityChanged?(updated)
        if !updated {
            // We just flipped to built-in-speaker. Drop any in-flight
            // playback so the user doesn't get a half-second burst of
            // speaker audio before the route's new state takes
            // effect downstream. Same teardown as `stop()` does on
            // mode change, but here it's transient — when the user
            // reconnects headphones, the engine starts back up
            // automatically.
            realtimeAudioPlayer.stop()
            inFlightBufferCount = 0
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    /// Push the latest ElevenLabs credentials + voice into the service.
    /// Called by the view model on app launch and whenever the user
    /// changes either value in Settings. Passing nil clears (a stop
    /// signal — translations will fall back to iOS voice if the user
    /// is still in `.elevenLabs` mode but has cleared the key).
    func configureElevenLabs(apiKey: String?, voiceID: String?) {
        let keyLen = apiKey?.count ?? 0
        let voiceLen = voiceID?.count ?? 0
        elevenLabsAPIKey = apiKey
        elevenLabsVoiceID = voiceID
        elevenLabsDiagnosticLogger?("configureElevenLabs: keyLen=\(keyLen) voiceID='\(voiceID ?? "nil")' (\(voiceLen) chars)")
    }

    /// Push the latest MiniMax credentials + voice into the service.
    /// `apiKey` and `voiceID` are required; `groupID` is optional
    /// (newer MiniMax accounts derive it server-side from the API
    /// key, so leaving it nil/empty is supported). Mirrors
    /// `configureElevenLabs`; passing nil for any field clears the
    /// corresponding slot and the runtime falls back to iOS voice
    /// if the user is still in `.miniMax` mode but the API key has
    /// disappeared.
    func configureMiniMax(apiKey: String?, groupID: String?, voiceID: String?) {
        let keyLen = apiKey?.count ?? 0
        let groupLen = groupID?.count ?? 0
        let voiceLen = voiceID?.count ?? 0
        miniMaxAPIKey = apiKey
        miniMaxGroupID = groupID
        miniMaxVoiceID = voiceID
        miniMaxDiagnosticLogger?("configureMiniMax: keyLen=\(keyLen) groupIDLen=\(groupLen) voiceID='\(voiceID ?? "nil")' (\(voiceLen) chars)")
    }

    /// Feed a transcript delta into the on-device TTS path OR the
    /// ElevenLabs path, depending on `mode`. The service buffers
    /// fragments in `pendingText` until a sentence-final punctuation
    /// mark arrives (Latin `.`/`?`/`!` or CJK `。`/`？`/`！`), the
    /// buffer hits the long-utterance threshold, or the 1.1 s idle
    /// timer fires. That keeps spoken output natural ("sentence-by-
    /// sentence") rather than choppy word-by-word.
    ///
    /// For `.elevenLabs` we synthesize via the REST API and feed the
    /// returned PCM through the same realtime-audio engine OpenAI
    /// Realtime uses (both stream 24 kHz mono).
    func enqueue(_ text: String) {
        guard mode.usesOnDeviceTTS || mode.usesElevenLabs || mode.usesMiniMax else { return }

        pendingText.append(text)

        // Section 4 — phrase-buffering rewrite.
        //
        // Old behaviour: any sentence-final punct (`.`, `?`, `!`,
        // `。`, etc.) flushed the buffer immediately. For Chinese /
        // Japanese the LLM often outputs short clauses ending in
        // 。 that are 4–8 characters long; speaking those one at a
        // time produced the "choppy one-word audio" the user
        // reported.
        //
        // New flush conditions, in priority order:
        //   1. Buffer crosses long-utterance threshold (120 chars)
        //      → speak unconditionally (otherwise long sentences
        //      delay forever waiting for a punct).
        //   2. Buffer ends with sentence-final punct AND is at
        //      least `minSpeakableChars` long → flush.
        //   3. Buffer ends with phrase boundary (`,` `;` `:` `、`
        //      `；`) AND is at least 2× minSpeakableChars long →
        //      flush. (Mid-sentence phrase breaks are only
        //      acceptable when the buffer is already big.)
        //   4. Idle for 1.1 s with no new text → flush whatever's
        //      there. Catch-all for streams that end without
        //      punctuation.
        //
        // The minimum-length gate prevents the "Du." / "Ja." kind
        // of single-word audio bursts when the LLM streams in tiny
        // increments. Once `minSpeakableChars` (12 by default) is
        // satisfied, sentences flush at natural boundaries; below
        // that we lean on the idle timer.
        let flushReason = decideFlush(for: pendingText)
        switch flushReason {
        case .none:
            // Keep buffering. Reset the idle-timer so streams that
            // pause briefly mid-sentence don't trigger a premature
            // flush.
            flushTask?.cancel()
            flushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_100_000_000)
                guard !Task.isCancelled else { return }
                self?.speakPendingText(reason: "idle-timer-1100ms")
            }

        case .longUtterance, .sentenceEnd, .phraseBoundary:
            speakPendingText(reason: flushReason.rawValue)
        }
    }

    /// Why a buffered delta should be flushed to TTS — or stay
    /// buffered. Surfaces in diagnostic logs so the rhythm of TTS
    /// output is debuggable from a single export.
    private enum FlushReason: String {
        case none = "buffering"
        case longUtterance = "long-utterance-120-chars"
        case sentenceEnd = "sentence-end-punct"
        case phraseBoundary = "phrase-boundary-comma"
    }

    /// Section 4 — central flush decision. Pure function; reads
    /// `text` only, no side effects, so it's easy to unit-test the
    /// rhythm independently of the TTS engines.
    private func decideFlush(for text: String) -> FlushReason {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let length = trimmed.count
        guard length > 0 else { return .none }

        // 1. Hard ceiling — speak no matter what to avoid runaway
        //    buffering on punct-less streams.
        if length >= 120 { return .longUtterance }

        // 2. Sentence-final punctuation. Latin + CJK forms.
        let sentenceEnds: Set<Character> = [".", "!", "?", "\n", "。", "！", "？"]
        if let last = trimmed.last, sentenceEnds.contains(last) {
            // Only flush at sentence boundaries when the buffer is
            // long enough to be a useful spoken chunk. Below the
            // threshold we wait for the idle timer — prevents
            // 1-word "Yes." bursts on short LLM deltas.
            if length >= Self.minSpeakableChars { return .sentenceEnd }
        }

        // 3. Phrase boundaries (commas, semicolons). Only at higher
        //    thresholds, so we don't fragment in the middle of a
        //    short sentence.
        let phraseEnds: Set<Character> = [",", ";", ":", "、", "；", ":"]
        if let last = trimmed.last, phraseEnds.contains(last) {
            if length >= (Self.minSpeakableChars * 2) {
                return .phraseBoundary
            }
        }

        return .none
    }

    /// Minimum chars in `pendingText` before a sentence-final
    /// punct triggers a flush. Anything shorter waits for the
    /// idle timer. Tuned to ~3 short words / 6–8 CJK characters
    /// — covers the "Du.", "Ja.", "好。" fragments without
    /// blocking real short replies like "Got it." (7 chars).
    private static let minSpeakableChars = 12

    /// Play the preview phrase through the on-device synthesizer. This is
    /// the "Test Headphone Audio" button in Settings and is intentionally
    /// independent of `mode` — the user is explicitly probing the audio
    /// route. Caller should disable the button when `mode == .off`.
    func speakPreview() {
        speak(previewPhrase)
    }

    /// Entry point for the TRANSLATOR'S native audio stream (OpenAI
    /// Realtime, Qwen3.5-LiveTranslate, etc). We only accept it when
    /// the user has explicitly selected `.serverStreaming` as the
    /// voice — in `.elevenLabs` mode we synthesize ourselves, and
    /// playing both would double-speak every sentence with two
    /// different voices overlapping.
    ///
    /// (`.onDevice` / `.off` modes drop it on the floor the same way
    /// they did before — they don't use the realtime audio engine at
    /// all.)
    func enqueueRealtimeAudio(_ data: Data) {
        guard mode == .serverStreaming, !data.isEmpty else { return }
        playRealtimePCMBuffer(data)
    }

    /// Internal playback path used by BOTH the native provider audio
    /// (via `enqueueRealtimeAudio` above) AND the ElevenLabs
    /// synthesize result (via `speakViaElevenLabs` below). Both
    /// payloads are 24 kHz mono PCM16 LE, so they share the engine.
    ///
    /// Back-pressure policy: drop NEWEST when the queue is full. The
    /// previous policy called `realtimeAudioPlayer.stop()` on
    /// overflow, which flushes the entire scheduled queue and
    /// produces an audible silence gap. Dropping the newest chunk
    /// instead keeps the already-queued audio playing smoothly; the
    /// user simply hears a slightly trimmed translation when text is
    /// faster than audio (which is already several seconds ahead by
    /// the time we hit the cap).
    private func playRealtimePCMBuffer(_ data: Data) {
        // Route gate. Translation audio is suppressed when the only
        // output is the built-in speaker — see `handleRouteChange`
        // for the rationale (feedback into the mic + social
        // appropriateness). We surface the skip count so the user
        // sees the deliberate drop in Diagnostics instead of
        // assuming the audio path is broken.
        if !isExternalOutputActive {
            droppedSpeakerChunkCount &+= 1
            if droppedSpeakerChunkCount == 1 || droppedSpeakerChunkCount % 50 == 0 {
                let msg = "Audio dropped (no external output, \(droppedSpeakerChunkCount)×) — connect headphones / AirPods / Bluetooth to hear translation."
                NSLog("[SpeechKey] \(msg)")
                // Forward to whichever engine logger is wired. We
                // don't know which engine this chunk came from at
                // this layer; send to both — the diagnostic export
                // dedupes by category prefix anyway.
                elevenLabsDiagnosticLogger?(msg)
                miniMaxDiagnosticLogger?(msg)
            }
            return
        }

        if inFlightBufferCount >= Constants.Audio.maxRealtimePlaybackBuffersInFlight {
            droppedBufferCount += 1
            if droppedBufferCount == 1 || droppedBufferCount % 25 == 0 {
                NSLog("[SpeechKey] Audio back-pressure: dropped \(droppedBufferCount) chunk(s) — text is faster than audio.")
            }
            return
        }

        guard let buffer = makeFloatBuffer(fromPCM16LittleEndian: data) else { return }

        do {
            try ensureRealtimeAudioEngineRunning()
        } catch {
            return
        }

        inFlightBufferCount += 1
        // The completion handler runs on the audio render thread. We hop
        // back to the main actor before mutating any state. Capturing self
        // weakly + going through a small helper keeps Swift 6 strict
        // concurrency happy.
        realtimeAudioPlayer.scheduleBuffer(buffer) { [weak self] in
            Task { @MainActor [weak self] in
                self?.decrementInFlightBuffers()
            }
        }
    }

    private func decrementInFlightBuffers() {
        inFlightBufferCount = max(0, inFlightBufferCount - 1)
    }

    func stop() {
        flushTask?.cancel()
        flushTask = nil
        elevenLabsActiveTask?.cancel()
        elevenLabsActiveTask = nil
        elevenLabsQueue.removeAll()
        miniMaxActiveTask?.cancel()
        miniMaxActiveTask = nil
        miniMaxQueue.removeAll()
        pendingText = ""
        synthesizer.stopSpeaking(at: .immediate)
        realtimeAudioPlayer.stop()
        inFlightBufferCount = 0
        droppedBufferCount = 0
    }

    /// Tear down the playback engine entirely (called when translation ends or
    /// the user disables spoken output). Frees the audio render thread until
    /// the next translation session starts.
    func shutdownEngine() {
        realtimeAudioPlayer.stop()
        if realtimeAudioEngine.isRunning {
            realtimeAudioEngine.stop()
        }
        inFlightBufferCount = 0
    }

    // MARK: - Internal

    private func speakPendingText(reason: String = "manual") {
        let text = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingText = ""
        flushTask?.cancel()
        flushTask = nil

        guard !text.isEmpty else { return }
        // Section 4 — emit a single diagnostic per FLUSH (not per
        // delta), so the diagnostic export shows the natural
        // rhythm of TTS calls. Use whichever engine logger is
        // wired so the message lands in the right category.
        let flushMsg = "TTS flush [\(reason)] len=\(text.count) mode=\(mode.rawValue)"
        NSLog("[SpeechKey] \(flushMsg)")
        if mode.usesElevenLabs {
            elevenLabsDiagnosticLogger?(flushMsg)
            speakViaElevenLabs(text)
        } else if mode.usesMiniMax {
            miniMaxDiagnosticLogger?(flushMsg)
            speakViaMiniMax(text)
        } else {
            speak(text)
        }
    }

    private func speak(_ text: String) {
        // Same route gate as `playRealtimePCMBuffer`. iOS' built-in
        // synthesizer routes through whatever AVAudioSession output
        // is active, so without this check the phone speaker would
        // still chatter even though the policy is "headphones only".
        if !isExternalOutputActive {
            droppedSpeakerChunkCount &+= 1
            if droppedSpeakerChunkCount == 1 || droppedSpeakerChunkCount % 50 == 0 {
                NSLog("[SpeechKey] iOS-voice utterance dropped — no external audio route.")
            }
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: voiceIdentifier)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.92
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        synthesizer.speak(utterance)
    }

    /// Add `text` to the ElevenLabs sentence queue. The queue is
    /// drained sequentially — sentence N+1's synthesize call doesn't
    /// start until sentence N's audio has reached the playback engine,
    /// so order is preserved and no sentence gets cancelled mid-call.
    ///
    /// Failure policy: NO automatic fallback to the iOS voice on
    /// synth errors. The previous version did `speak(text)` from the
    /// catch block, but that caused a jarring "Rachel… Rachel… SYSTEM
    /// VOICE… Rachel" hop whenever any individual call hit a rate
    /// limit or network blip. Consistency of voice beats one missed
    /// sentence — failures are logged via NSLog for diagnostics.
    /// The user can still see the sentence on screen.
    private func speakViaElevenLabs(_ text: String) {
        guard let key = elevenLabsAPIKey, !key.isEmpty else {
            let msg = "speakViaElevenLabs aborted — no API key configured. SpeechOutputService cache is empty; key may not have been pushed via configureElevenLabs."
            NSLog("[SpeechKey] \(msg)")
            elevenLabsDiagnosticLogger?(msg)
            return
        }
        guard let voiceID = elevenLabsVoiceID, !voiceID.isEmpty else {
            let msg = "speakViaElevenLabs aborted — no voice ID set. Should never happen since defaultVoiceID is non-nil (Rachel)."
            NSLog("[SpeechKey] \(msg)")
            elevenLabsDiagnosticLogger?(msg)
            return
        }

        elevenLabsDiagnosticLogger?("speakViaElevenLabs queued: textLen=\(text.count) voiceID='\(voiceID)' queueDepth=\(elevenLabsQueue.count + 1)")
        elevenLabsQueue.append(text)
        drainElevenLabsQueue(apiKey: key, voiceID: voiceID)
    }

    /// Pull the next sentence off the queue and synthesize it. Calls
    /// itself recursively (via the defer block) until the queue is
    /// empty. Re-entrancy is guarded by `elevenLabsActiveTask != nil`
    /// — only one HTTP synthesize runs at a time.
    private func drainElevenLabsQueue(apiKey: String, voiceID: String) {
        guard elevenLabsActiveTask == nil else { return }
        guard !elevenLabsQueue.isEmpty else { return }

        let next = elevenLabsQueue.removeFirst()
        elevenLabsActiveTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                self.elevenLabsActiveTask = nil
                // Re-arm with the LATEST key/voice in case the user
                // changed them while a sentence was in flight.
                if let nextKey = self.elevenLabsAPIKey, !nextKey.isEmpty,
                   let nextVoice = self.elevenLabsVoiceID, !nextVoice.isEmpty {
                    self.drainElevenLabsQueue(apiKey: nextKey, voiceID: nextVoice)
                }
            }
            do {
                let pcm = try await ElevenLabsTTSService.synthesize(
                    text: next,
                    voiceID: voiceID,
                    apiKey: apiKey
                )
                // Mode could have flipped while we were awaiting the
                // network call. Only feed audio if the user is still
                // expecting ElevenLabs output.
                guard self.mode.usesElevenLabs else {
                    self.elevenLabsDiagnosticLogger?("ElevenLabs response discarded — mode flipped to \(self.mode.rawValue) during synth")
                    return
                }
                self.elevenLabsDiagnosticLogger?("ElevenLabs synth ok: textLen=\(next.count) pcmBytes=\(pcm.count)")
                // Go straight to the internal player — the public
                // `enqueueRealtimeAudio` rejects anything that isn't
                // `.serverStreaming` mode (to suppress native
                // provider audio), but ElevenLabs IS authorised to
                // play through this same engine.
                self.playRealtimePCMBuffer(pcm)
            } catch is CancellationError {
                // stop() called or mode flipped — abandon the queue
                // entirely so we don't keep draining stale text.
                self.elevenLabsDiagnosticLogger?("ElevenLabs synth cancelled — queue cleared")
                self.elevenLabsQueue.removeAll()
            } catch let error as ElevenLabsTTSService.ServiceError {
                let msg = "ElevenLabs synth failed: \(error.localizedDescription) — sentence skipped, NO iOS-voice fallback (would cause voice-hop)."
                NSLog("[SpeechKey] \(msg)")
                self.elevenLabsDiagnosticLogger?(msg)
            } catch {
                let msg = "ElevenLabs unexpected error: \(error.localizedDescription) — sentence skipped."
                NSLog("[SpeechKey] \(msg)")
                self.elevenLabsDiagnosticLogger?(msg)
            }
        }
    }

    // `shouldSpeakImmediately` removed in Section 4 rewrite — the
    // new `decideFlush(for:)` returns a richer `FlushReason` and
    // is used directly inside `enqueue`.

    /// Phase 9M/N — pre-warm the realtime audio engine so the
    /// output graph is producing samples (silent buffer until
    /// real TTS arrives). iOS only commits Bluetooth A2DP route
    /// to AirPods when the output graph is actively producing
    /// samples; an input-only `AudioCaptureService` engine
    /// leaves the output dead and iOS falls back to the built-
    /// in receiver (Apple Developer forum thread 737904).
    ///
    /// Phase 9N refinement: 9M only started the engine without
    /// scheduling buffers, which doesn't actually produce
    /// audible output (AVAudioPlayerNode with no scheduled
    /// content idles silently and doesn't signal "active" to
    /// iOS). 9N attaches a dedicated keep-alive player and
    /// schedules a looping silent buffer at the HARDWARE
    /// format — that guarantees real samples flow through the
    /// mixer to the output route, triggering A2DP commit.
    ///
    /// Called by `TranslationViewModel` right after
    /// `AudioCaptureService.startCapture()` completes, so the
    /// route resolves to A2DP before the user looks at the
    /// "Audio On/No Output" pill.
    ///
    /// Non-throwing facade — failures are logged but don't
    /// abort recording start. If pre-warm fails the route still
    /// resolves on the first real TTS chunk, just with a brief
    /// "No Output" flicker.
    func prewarmOutputEngine() {
        do {
            try ensureRealtimeAudioEngineRunning()
            try startRouteKeepAlive()
        } catch {
            NSLog("[SpeechKey] Output prewarm failed: \(error.localizedDescription)")
        }
    }

    /// Phase 9N — attach a separate `AVAudioPlayerNode`
    /// (`routeKeepAlivePlayer`) to the same engine, configured
    /// with the HARDWARE output format (read from the engine's
    /// `outputNode`). Schedule one looping silent buffer so the
    /// node produces real (silent) samples continuously while
    /// the session is active. iOS sees the output as "live" and
    /// commits A2DP to AirPods/headphones cleanly.
    ///
    /// Idempotent — safe to call repeatedly. The buffer schedule
    /// runs forever (loops option) until the engine is stopped
    /// or the player is explicitly halted.
    private func startRouteKeepAlive() throws {
        // The hardware output format is what iOS will route to
        // A2DP / speaker / receiver. Reading it from the engine
        // after `start()` gives us the canonical
        // sample-rate + channel-count that the output port
        // negotiated with the BT stack (usually 48 kHz stereo).
        let hwFormat = realtimeAudioEngine.outputNode.outputFormat(forBus: 0)

        // Sanity: if sample rate is 0 the engine isn't really
        // running yet — bail and let the next prewarm call
        // try again.
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AppError.audioSetupFailed("Output format unavailable for keep-alive")
        }

        if !isRouteKeepAliveAttached {
            realtimeAudioEngine.attach(routeKeepAlivePlayer)
            realtimeAudioEngine.connect(
                routeKeepAlivePlayer,
                to: realtimeAudioEngine.mainMixerNode,
                format: hwFormat
            )
            isRouteKeepAliveAttached = true
        }

        // Allocate 200 ms of silence at the hardware format.
        // Loop forever so the route stays alive across the
        // entire recording session — even periods with no TTS.
        let frameCount = AVAudioFrameCount(hwFormat.sampleRate * 0.2)
        guard let silentBuffer = AVAudioPCMBuffer(pcmFormat: hwFormat, frameCapacity: frameCount) else {
            throw AppError.audioSetupFailed("Could not allocate keep-alive buffer")
        }
        silentBuffer.frameLength = frameCount
        // pcmFormatFloat32 / pcmFormatInt16 buffers are
        // zero-initialised by Apple, but be explicit so the
        // contract is obvious in code review.
        if let channels = silentBuffer.floatChannelData {
            for ch in 0..<Int(hwFormat.channelCount) {
                memset(channels[ch], 0, Int(frameCount) * MemoryLayout<Float>.size)
            }
        }

        if routeKeepAlivePlayer.isPlaying == false {
            routeKeepAlivePlayer.scheduleBuffer(
                silentBuffer,
                at: nil,
                options: .loops,
                completionHandler: nil
            )
            routeKeepAlivePlayer.play()
        }
    }

    private func ensureRealtimeAudioEngineRunning() throws {
        // Fail-soft: if the audio format couldn't be constructed at
        // startup (rare device-specific issue), bail with a structured
        // error instead of crashing. Callers already handle thrown
        // errors by skipping audio playback.
        guard let realtimeAudioFormat = realtimeAudioFormat else {
            throw AppError.audioSetupFailed("Audio output format unavailable on this device.")
        }
        if !isRealtimeAudioEngineConfigured {
            realtimeAudioEngine.attach(realtimeAudioPlayer)
            realtimeAudioEngine.connect(
                realtimeAudioPlayer,
                to: realtimeAudioEngine.mainMixerNode,
                format: realtimeAudioFormat
            )
            realtimeAudioEngine.prepare()
            isRealtimeAudioEngineConfigured = true
        }

        if !realtimeAudioEngine.isRunning {
            // We deliberately do NOT call AVAudioSession.setActive here —
            // AudioCaptureService owns that. Trying to set it active from two
            // places causes the session to bounce when capture stops.
            try realtimeAudioEngine.start()
        }

        if !realtimeAudioPlayer.isPlaying {
            realtimeAudioPlayer.play()
        }
    }

    private func makeFloatBuffer(fromPCM16LittleEndian data: Data) -> AVAudioPCMBuffer? {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let realtimeAudioFormat = realtimeAudioFormat,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: realtimeAudioFormat,
                frameCapacity: AVAudioFrameCount(sampleCount)
              ),
              let floatData = buffer.floatChannelData?[0] else {
            return nil
        }

        // Vectorized Int16 LE → Float conversion via Accelerate. The
        // previous version walked every sample in a Swift `for` loop on
        // the main actor — that scaled at ~2 µs/sample, so a 170 ms chunk
        // (≈4 080 samples) cost ~8 ms of MainActor time per chunk. With
        // chunks arriving 5–6×/s during streaming translations, the loop
        // alone was burning ~50 ms/s of UI thread, which made transcript
        // scrolling stutter whenever audio output was enabled.
        //
        // vDSP_vflt16 converts the entire chunk in one SIMD pass; the
        // subsequent vsmul applies the 1/32768 scale. Together they cost
        // <100 µs on the same chunk size.
        //
        // We rely on the device being little-endian (every iOS device
        // since the original iPhone has been). The Int16 reinterpretation
        // assumes that.
        data.withUnsafeBytes { rawBuffer in
            guard let int16Base = rawBuffer.baseAddress?
                    .assumingMemoryBound(to: Int16.self) else { return }
            vDSP_vflt16(int16Base, 1, floatData, 1, vDSP_Length(sampleCount))
            var scale: Float = 1.0 / 32768.0
            vDSP_vsmul(floatData, 1, &scale, floatData, 1, vDSP_Length(sampleCount))
            // Hard-clip into [-1, 1] in case the server ever sends a
            // sample at exactly Int16.min (which scales to -1.00003…).
            var lower: Float = -1.0
            var upper: Float = 1.0
            vDSP_vclip(floatData, 1, &lower, &upper, floatData, 1, vDSP_Length(sampleCount))
        }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        return buffer
    }

    // MARK: - MiniMax synthesis path
    //
    // Structural copy of the ElevenLabs path above. Two reasons we
    // don't share a generic implementation:
    //   1. The credential surface differs (single key vs. key +
    //      group ID), so the cancellation re-arm closure would have
    //      to capture different state shapes.
    //   2. Diagnostic-logger labelling needs to be per-engine so the
    //      user's diagnostic export shows which engine actually
    //      produced silence — a generic implementation would either
    //      lose that signal or need a string tag passed through
    //      every helper.
    // The duplication is small, and keeping the two paths separate
    // makes it trivial to evolve one engine without touching the
    // other.

    /// Add `text` to the MiniMax sentence queue. Sequential drain —
    /// same policy as ElevenLabs (one sentence in flight at a time,
    /// no auto-fallback to iOS voice on transient failure to
    /// avoid voice-hopping mid-conversation). Only the API key and
    /// voice ID are required — Group ID is optional and may be nil
    /// for newer MiniMax accounts.
    private func speakViaMiniMax(_ text: String) {
        guard let key = miniMaxAPIKey, !key.isEmpty else {
            let msg = "speakViaMiniMax aborted — no API key configured. SpeechOutputService cache is empty; key may not have been pushed via configureMiniMax."
            NSLog("[SpeechKey] \(msg)")
            miniMaxDiagnosticLogger?(msg)
            return
        }
        guard let voiceID = miniMaxVoiceID, !voiceID.isEmpty else {
            let msg = "speakViaMiniMax aborted — no voice ID set. defaultVoiceID for .miniMax should be 'English_Trustworth_Man' (first entry in availableVoices)."
            NSLog("[SpeechKey] \(msg)")
            miniMaxDiagnosticLogger?(msg)
            return
        }

        // Group ID is optional in the modern MiniMax API. We forward
        // whatever's cached — empty / nil is fine, the service then
        // hits the bare endpoint and lets the server resolve
        // attribution from the API key alone.
        let group = miniMaxGroupID ?? ""
        miniMaxDiagnosticLogger?("speakViaMiniMax queued: textLen=\(text.count) voiceID='\(voiceID)' groupID=\(group.isEmpty ? "<unset>" : "<set, \(group.count) chars>") queueDepth=\(miniMaxQueue.count + 1)")
        miniMaxQueue.append(text)
        drainMiniMaxQueue(apiKey: key, groupID: group.isEmpty ? nil : group, voiceID: voiceID)
    }

    /// Pull the next sentence off the MiniMax queue and synthesize
    /// it via the STREAMING endpoint. The streaming SSE response
    /// yields PCM chunks as MiniMax generates them, so playback can
    /// begin within ~200-400 ms of the POST instead of waiting for
    /// the entire synth to complete (which is ~500-1500 ms for short
    /// text). Each chunk is fed straight into
    /// `playRealtimePCMBuffer`, the same engine that handles OpenAI
    /// Realtime and ElevenLabs PCM, so the audio path itself is
    /// unchanged.
    ///
    /// Re-entrancy / cancel / re-arm semantics mirror
    /// `drainElevenLabsQueue` — single in-flight Task guard, no
    /// iOS-voice fallback on transient errors (would cause
    /// voice-hop), drain next sentence after this one finishes.
    /// `groupID` is optional and only added as a query parameter
    /// when present (newer MiniMax accounts derive it from the API
    /// key alone).
    private func drainMiniMaxQueue(apiKey: String, groupID: String?, voiceID: String) {
        guard miniMaxActiveTask == nil else { return }
        guard !miniMaxQueue.isEmpty else { return }

        let next = miniMaxQueue.removeFirst()
        let startedAt = Date()
        miniMaxActiveTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                self.miniMaxActiveTask = nil
                if let nextKey = self.miniMaxAPIKey, !nextKey.isEmpty,
                   let nextVoice = self.miniMaxVoiceID, !nextVoice.isEmpty {
                    self.drainMiniMaxQueue(apiKey: nextKey, groupID: self.miniMaxGroupID, voiceID: nextVoice)
                }
            }
            let stream = MiniMaxTTSService.synthesizeStreaming(
                text: next,
                voiceID: voiceID,
                apiKey: apiKey,
                groupID: groupID
            )
            var firstChunkLatencyMs: Int?
            var totalChunks = 0
            var totalBytes = 0
            do {
                for try await pcm in stream {
                    // Mode could flip mid-stream (user toggled audio
                    // off, switched provider, etc). Abandon the rest
                    // of the chunks rather than pumping them into a
                    // now-irrelevant playback engine.
                    guard self.mode.usesMiniMax else {
                        self.miniMaxDiagnosticLogger?("MiniMax stream discarded — mode flipped to \(self.mode.rawValue) mid-stream (chunks=\(totalChunks), bytes=\(totalBytes))")
                        return
                    }
                    if firstChunkLatencyMs == nil {
                        firstChunkLatencyMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                        self.miniMaxDiagnosticLogger?("MiniMax first audio chunk in \(firstChunkLatencyMs!) ms (textLen=\(next.count))")
                    }
                    totalChunks += 1
                    totalBytes += pcm.count
                    self.playRealtimePCMBuffer(pcm)
                }
                let totalMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                self.miniMaxDiagnosticLogger?("MiniMax stream complete: chunks=\(totalChunks) bytes=\(totalBytes) total=\(totalMs)ms firstChunk=\(firstChunkLatencyMs.map { "\($0)ms" } ?? "<no audio>")")
            } catch is CancellationError {
                self.miniMaxDiagnosticLogger?("MiniMax stream cancelled — queue cleared")
                self.miniMaxQueue.removeAll()
            } catch let error as MiniMaxTTSService.ServiceError {
                let msg = "MiniMax stream failed: \(error.localizedDescription) — sentence skipped, NO iOS-voice fallback (would cause voice-hop). chunks=\(totalChunks) bytes=\(totalBytes)"
                NSLog("[SpeechKey] \(msg)")
                self.miniMaxDiagnosticLogger?(msg)
            } catch {
                let msg = "MiniMax stream unexpected error: \(error.localizedDescription) — sentence skipped. chunks=\(totalChunks) bytes=\(totalBytes)"
                NSLog("[SpeechKey] \(msg)")
                self.miniMaxDiagnosticLogger?(msg)
            }
        }
    }
}

extension SpeechOutputService: AVSpeechSynthesizerDelegate {}
