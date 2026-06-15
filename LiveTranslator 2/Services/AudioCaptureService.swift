import Foundation
import AVFoundation
import Combine

/// Captures microphone audio using `AVAudioEngine` + an installed tap on the
/// input node. We deliberately do **not** use `AVCaptureSession` for live mic
/// capture: on iOS the capture-session audio path goes through Core Audio HAL
/// and doesn't reliably honor `AVAudioSession.setPreferredInput`, which is
/// what produces the "Listening / waiting for speech" dead state where the
/// delegate either never fires or only delivers silent buffers (especially
/// with AirPods, USB headsets, and after a route change).
///
/// Threading model
/// ---------------
/// - `sessionQueue` owns all mutable state related to the engine lifecycle
///   and route changes.
/// - The tap closure runs on AVAudioEngine's render context (a real-time
///   audio thread). We do as little as possible there: copy + convert the
///   buffer, push the resulting bytes onto a Combine subject, and emit a
///   level update at most every ~80 ms to the main queue.
final class AudioCaptureService: NSObject {
    static let shared = AudioCaptureService()

    let audioDataSubject = PassthroughSubject<Data, Never>()
    let audioLevelSubject = PassthroughSubject<[Float], Never>()
    let interruptionSubject = PassthroughSubject<AudioCaptureInterruption, Never>()
    let routeChangeSubject = PassthroughSubject<String, Never>()
    /// Emits free-form diagnostic strings about the audio pipeline. The view
    /// model writes them into the diagnostics store so they show up in the
    /// Settings → Share Debug Report output — crucial for figuring out
    /// whether the tap is firing at all on a user's device.
    let diagnosticSubject = PassthroughSubject<String, Never>()

    private let converter = AudioFormatConverter.shared
    private let sessionQueue = DispatchQueue(label: "com.speechkey.audio.session", qos: .userInitiated)
    private var engine = AVAudioEngine()
    private var notificationCancellables = Set<AnyCancellable>()
    private var isRunning = false
    private var lastInputRouteDescription = "Built-in Microphone"
    private var lastAudioBufferDate = Date.distantPast
    private var lastNonSilentAudioDate = Date.distantPast
    private var audioTapWatchdogWorkItem: DispatchWorkItem?

    /// Generation counter that invalidates pending route-change recovery
    /// `asyncAfter` blocks when a newer route change supersedes them.
    private var routeRecoveryGeneration = 0
    private var lastLevelEmissionAt = Date.distantPast
    /// Set to true the first time we see a non-empty buffer in the tap
    /// callback for the current capture session. Used to emit a one-shot
    /// diagnostic so we can confirm the audio path actually fired.
    private var hasReceivedFirstBuffer = false
    private var emptyBufferStreak = 0

    // MARK: - Phase 9B telemetry

    /// 2 s sliding-window aggregator for RMS / Peak levels. Emits
    /// one structured log line at the end of each window. Lets
    /// the investigator compare AirPods-HFP traces against
    /// iPhone-mic traces side by side.
    private var levelWindowStartedAt: Date = Date.distantPast
    private var levelWindowMaxRMS: Float = 0
    private var levelWindowMaxPeak: Float = 0
    private var levelWindowSumRMS: Double = 0
    private var levelWindowBufferCount: Int = 0
    private let levelWindowSeconds: TimeInterval = 2.0

    /// VAD state machine. Flips on the RMS-above-threshold rule
    /// already used by `lastNonSilentAudioDate`. State transitions
    /// emit `[vad]` log lines so we can correlate them against
    /// transcript-arrival timestamps.
    private enum VADState: String { case silent, speaking }
    private var vadState: VADState = .silent

    /// AVAudioEngine sanity. A counter of consecutive buffers
    /// that arrived but were either zero-length OR all-zero PCM
    /// (engine "alive" but feeding garbage). Once it crosses
    /// `sanityZeroBufferThreshold` we emit one suspicious-looking
    /// log line so the investigator can correlate against route
    /// changes or stalls. Reset on any non-zero buffer.
    private var consecutiveZeroPCMBuffers: Int = 0
    private let sanityZeroBufferThreshold: Int = 50

    /// Timestamp of the most recent successful `startCaptureOnSessionQueue`.
    /// Used to suppress the self-triggered route-change notifications that
    /// iOS emits in response to our own `setCategory`/`setActive` calls.
    /// Without this, the change handler scheduled a recovery in 0.35 s
    /// which restarted capture, which emitted another route change, which…
    /// (Classic feedback loop — produced the "startCapture every second,
    /// tap never fires" symptom in the diagnostics.)
    private var lastCaptureStartedAt = Date.distantPast
    /// Suppression window: any route-change notification arriving within
    /// this many seconds of a fresh start is assumed to be self-induced.
    private let routeChangeSelfTriggerSuppressionSeconds: TimeInterval = 1.5

    /// User-selected latency profile. Read at start time to size the tap
    /// buffer and the AVAudioSession I/O duration. Changes apply to the
    /// next start (or immediately if already running — we restart cleanly).
    private var latencyMode: AudioLatencyMode = .balanced

    private override init() {
        super.init()
        observeAudioSessionNotifications()
    }

    // MARK: - Public API

    func requestPermission() async -> Bool {
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        } else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func startCapture() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [weak self] in
                guard let self = self else {
                    continuation.resume(throwing: AppError.audioSetupFailed("Audio service is unavailable."))
                    return
                }
                do {
                    try self.startCaptureOnSessionQueue()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stopCapture() {
        sessionQueue.async { [weak self] in
            self?.stopCaptureOnSessionQueue()
        }
    }

    /// Linear multiplier applied to every PCM sample before it
    /// reaches the converter / network. `1.0` = unity (no boost),
    /// `4.0` = 12 dB headroom for very quiet speakers / distant mics.
    /// Updated via `setInputGain(_:)` on the session queue so it
    /// never races with the audio tap.
    ///
    /// Clamping inside `process(buffer:)` prevents the gain from
    /// causing Int16 overflow — anything above 1.0 saturates at
    /// ±1.0 (full-scale) rather than wrapping around as noise.
    private var inputGain: Float = 1.0

    func setInputGain(_ gain: Float) {
        let clamped = min(max(gain, 1.0), 4.0)
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            guard abs(self.inputGain - clamped) > 0.001 else { return }
            self.inputGain = clamped
            self.diagnosticSubject.send("Input gain set to \(String(format: "%.1f", clamped))×")
        }
    }

    /// Current user-selected input source preference. Read by
    /// `applyInputPreferenceOnSessionQueue` on every startCapture +
    /// route-change recovery so the choice survives device
    /// reconnects.
    ///
    /// Default is `.iPhoneMic` (changed from `.automatic` in the
    /// post-Phase-3 audit). Even if the view model never calls
    /// `setInputPreference(...)` for some reason, the service-level
    /// default already pins the input to the built-in microphone —
    /// safer than letting iOS auto-route to a HFP-Duplex Bluetooth
    /// headset.
    private var inputPreference: AudioInputPreference = .iPhoneMic

    func setInputPreference(_ pref: AudioInputPreference) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.inputPreference != pref else { return }
            let previous = self.inputPreference
            self.inputPreference = pref
            self.diagnosticSubject.send("Input preference set to \(pref.displayName)")
            if self.isRunning {
                // Phase 9K — no more category re-set on
                // preference change. The session category now
                // uniformly allows HFP + A2DP (since A2DP-only
                // breaks iOS route selection on .playAndRecord),
                // so toggling `.iPhoneMic ↔ .headset` only
                // affects setPreferredInput. The audio engine
                // doesn't need a restart for that.
                _ = previous   // intentionally unused — kept
                               // because tagged for telemetry above
                let session = AVAudioSession.sharedInstance()
                self.applyInputPreferenceOnSessionQueue(session: session)
            }
        }
    }

    /// Mirror of `inputPreference` for the output side. Section 1.1
    /// (Phase 3) — let the user force speaker or headphones via
    /// Settings → Audio Routing.
    private var outputPreference: AudioOutputPreference = .automatic

    func setOutputPreference(_ pref: AudioOutputPreference) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.outputPreference != pref else { return }
            self.outputPreference = pref
            self.diagnosticSubject.send("Output preference set to \(pref.displayName)")
            if self.isRunning {
                self.applyOutputPreferenceOnSessionQueue(
                    session: AVAudioSession.sharedInstance()
                )
            }
        }
    }

    /// Apply the user-selected output route via
    /// `overrideOutputAudioPort`. iOS's three states map cleanly:
    ///   - `.automatic`:    no override (default `.defaultToSpeaker`
    ///                       option on the category handles fallback)
    ///   - `.iPhoneSpeaker`: explicit `.speaker` override — wins even
    ///                       against connected headphones
    ///   - `.headphones`:    `.none` override + we tolerate the category
    ///                       default; if headphones are connected, iOS
    ///                       routes to them; if not, the receiver
    private func applyOutputPreferenceOnSessionQueue(session: AVAudioSession) {
        do {
            switch outputPreference {
            case .automatic, .headphones:
                // Phase 9L — NEVER call .speaker for the
                // automatic or headphones case, even when the
                // current route is empty / receiver. Apple's
                // WWDC-lab pattern (forum 741513) requires us
                // to leave iOS alone here so it can pick A2DP
                // for AirPods once the AVAudioEngine output
                // graph starts producing samples. The earlier
                // "if no external route, force speaker" logic
                // (Phase 9I/J) was actively breaking A2DP
                // because the route reads empty for ~50-200 ms
                // after setActive(true) and our speaker call
                // committed before A2DP could land.
                //
                // Trade-off: if the user has no headphones at
                // all and the session activates, the default
                // route is the built-in receiver (earpiece) on
                // .playAndRecord — too quiet. The user has
                // to pick `.iPhoneSpeaker` explicitly in
                // Settings if they want phone-speaker output.
                // This is the documented Apple way.
                try session.overrideOutputAudioPort(.none)
                diagnosticSubject.send("Output route: \(outputPreference == .automatic ? "automatic" : "headphones") (no override — letting iOS pick A2DP/etc)")
            case .iPhoneSpeaker:
                try session.overrideOutputAudioPort(.speaker)
                diagnosticSubject.send("Output route: iPhone speaker (forced)")
            }
        } catch {
            diagnosticSubject.send("Output route override failed: \(error.localizedDescription)")
        }
    }

    /// Resolve `inputPreference` against currently-available
    /// inputs and call `setPreferredInput` accordingly. Called from
    /// `startCaptureOnSessionQueue` and `setInputPreference`.
    private func applyInputPreferenceOnSessionQueue(session: AVAudioSession) {
        let available = session.availableInputs ?? []
        switch inputPreference {
        case .iPhoneMic:
            // Find the built-in mic — `portType == .builtInMic`. If
            // it's not in availableInputs (very rare on
            // jailbroken / sandboxed devices) we fall through to nil.
            if let builtIn = available.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
                diagnosticSubject.send("Preferred input: \(builtIn.portName) (locked iPhone Mic)")
            } else {
                try? session.setPreferredInput(nil)
                diagnosticSubject.send("Preferred input: default (iPhone Mic requested but built-in not found)")
            }
        case .headsetMic:
            // Prefer BT first, fall back to wired headset, then nil.
            if let bt = available.first(where: { $0.portType == .bluetoothHFP }) {
                try? session.setPreferredInput(bt)
                diagnosticSubject.send("Preferred input: \(bt.portName) (forced BT headset)")
            } else if let wired = available.first(where: { $0.portType == .headsetMic }) {
                try? session.setPreferredInput(wired)
                diagnosticSubject.send("Preferred input: \(wired.portName) (wired headset)")
            } else {
                try? session.setPreferredInput(nil)
                diagnosticSubject.send("Preferred input: default (headset requested but none connected)")
            }
        case .automatic:
            // Legacy behaviour — prefer BT HFP if available.
            if let bt = available.first(where: { $0.portType == .bluetoothHFP }) {
                try? session.setPreferredInput(bt)
                diagnosticSubject.send("Preferred input: \(bt.portName) (auto: BT HFP)")
            } else {
                try? session.setPreferredInput(nil)
                diagnosticSubject.send("Preferred input: default (auto: iOS picks)")
            }
        }
    }

    /// Set the user-selected latency profile. If capture is already running,
    /// transparently restart the engine so the new buffer size takes effect.
    /// If not running, the profile is applied on the next `startCapture()`.
    func setLatencyMode(_ mode: AudioLatencyMode) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.latencyMode != mode else { return }
            self.latencyMode = mode
            self.diagnosticSubject.send("Latency mode set to \(mode.displayName) (bufferSize=\(mode.bufferSize), ioDur=\(mode.preferredIOBufferDuration)s)")
            if self.isRunning {
                self.stopCaptureOnSessionQueue()
                do {
                    try self.startCaptureOnSessionQueue()
                } catch {
                    self.interruptionSubject.send(.mediaServicesReset)
                }
            }
        }
    }

    func currentOutputRouteDescription() -> String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard !outputs.isEmpty else { return "iPhone" }
        return outputs.map(\.portName).joined(separator: ", ")
    }

    func currentInputRouteDescription() -> String {
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs
        guard !inputs.isEmpty else { return lastInputRouteDescription }
        return inputs.map(\.portName).joined(separator: ", ")
    }

    /// Snapshot of the live AVAudioSession routing + format metadata.
    /// Surfaced in Settings (Section 1.3) so the user can verify that
    /// their preferences are actually taking effect. The bluetooth
    /// profile heuristic checks `portType` strings — `.bluetoothA2DP`
    /// = stereo high-quality (output-only), `.bluetoothHFP` = duplex
    /// mono (lower sample rate, used when the headset's mic is in
    /// play); detecting HFP means the audio path has the bandwidth
    /// degradation we tried to avoid.
    struct ActiveRouteSnapshot {
        let inputRoute: String
        let outputRoute: String
        let sampleRateHz: Double
        let channelCount: Int
        let ioBufferDurationMs: Double
        let bluetoothProfile: String?       // "A2DP", "HFP", "LE", nil
        let category: String                // .playAndRecord rawValue
    }

    func activeRouteSnapshot() -> ActiveRouteSnapshot {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        let inputs = route.inputs
        let outputs = route.outputs

        // Detect Bluetooth profile from the present port types. A2DP
        // appears as an output port (stereo playback only) while HFP
        // appears as both an input AND output (duplex narrow-band).
        let allPortTypes = (inputs + outputs).map(\.portType)
        let btProfile: String? = {
            if allPortTypes.contains(.bluetoothHFP)  { return "HFP (low-bandwidth duplex)" }
            if allPortTypes.contains(.bluetoothA2DP) { return "A2DP (high-quality stereo)" }
            if allPortTypes.contains(.bluetoothLE)   { return "LE Audio" }
            return nil
        }()

        let inputJoined = inputs.map(\.portName).joined(separator: ", ")
        let outputJoined = outputs.map(\.portName).joined(separator: ", ")
        return ActiveRouteSnapshot(
            inputRoute: inputJoined.isEmpty ? "—" : inputJoined,
            outputRoute: outputJoined.isEmpty ? "iPhone" : outputJoined,
            sampleRateHz: session.sampleRate,
            channelCount: max(session.inputNumberOfChannels, session.outputNumberOfChannels),
            ioBufferDurationMs: session.ioBufferDuration * 1000,
            bluetoothProfile: btProfile,
            category: session.category.rawValue
        )
    }

    // MARK: - Engine lifecycle

    private func startCaptureOnSessionQueue() throws {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()

        // Step 1: surface the OS-level permission state in diagnostics. If
        // the user revoked the mic in Settings while the app was running,
        // iOS happily delivers silent buffers without surfacing an error —
        // that's exactly the deadlock we're trying to debug.
        let permissionDescription = currentRecordPermissionDescription()
        diagnosticSubject.send("startCapture: mic permission = \(permissionDescription), inputAvailable = \(session.isInputAvailable), currentInputs = \(currentInputDescription(session: session))")

        do {
            guard session.isInputAvailable else {
                throw AppError.audioSetupFailed("Audio input is not available on this device.")
            }

            // Stay on `.default` mode. Earlier attempts to switch to
            // `.voiceChat` for built-in AEC backfired: that mode also
            // forces 16 kHz input + aggressive AGC + bandpass filtering
            // that mangles the audio enough that the STT models stop
            // recognising anything. We get AEC via the modern
            // per-engine API (see `setVoiceProcessingEnabled` below)
            // instead, which gives us echo cancellation WITHOUT the
            // mode's sample-rate-mangling side effects.
            // Phase 9G — gate `.allowBluetoothHFP` on the user's
            // input preference. Diagnostic logs revealed:
            //   * Even with `setPreferredInput(iPhone-Mikrofon)`,
            //     iOS still routes the input through AirPods HFP
            //     when HFP is allowed. The "preferred" API is a
            //     hint, not a guarantee.
            //   * Once HFP wins the input, the AirPods drop into
            //     bidirectional voice mode and A2DP playback dies
            //     mid-session. Markus' "audio toggle deactivates
            //     itself" report is the symptom.
            //   * 24 s zero-PCM streaks with `engine.isRunning=true`
            //     (Phase 9E `[audio-sanity]` lines) tracked back to
            //     this — HFP delivering muted audio from out-of-ear
            //     buds while we kept feeding silence to IST.
            //
            // Fix: when the user has explicitly locked the input to
            // iPhone-Mic, REMOVE `.allowBluetoothHFP` entirely so
            // iOS can't route the input through a Bluetooth headset.
            // BUT we MUST still set `.allowBluetoothA2DP` explicitly —
            // it is NOT implicit for `.playAndRecord` (counter to
            // my earlier comment) and dropping it silently kills
            // any A2DP Bluetooth output, producing the "No Output"
            // banner Markus reported. Output to AirPods/BT speakers
            // is the entire point of the translation playback, so
            // A2DP must stay on in every code path.
            // Phase 9R — empirical correction. Markus' device
            // test contradicted the WWDC-lab guidance from
            // Phase 9L: `.allowBluetoothA2DP` alone removed
            // AirPods from iOS' route picker entirely. The
            // screenshot showed only "iPhone" and "Lautsprecher"
            // as picker options — AirPods got kicked out of
            // the audio session. Without HFP allowed, iOS
            // appears to exclude Bluetooth devices from
            // `.playAndRecord` sessions on his iOS version.
            //
            // New strategy: allow BOTH HFP and A2DP, AND use
            // `setPrefersStereoOutputForPlayAndRecord(true)`
            // (iOS 18+). The stereo preference biases iOS
            // toward A2DP for output (HFP is mono-only),
            // while `setPreferredInput(builtInMic)` keeps
            // the input on iPhone. The trade-off vs Phase 9K
            // (pure HFP+A2DP without the stereo preference)
            // is the explicit hint that we WANT stereo —
            // which is what A2DP delivers.
            //
            // If iOS still routes input through AirPods HFP
            // despite this, we'll need the explicit user-
            // mode picker (Phase 10 redesign).
            let sessionOptions: AVAudioSession.CategoryOptions =
                [.allowBluetoothHFP, .allowBluetoothA2DP]
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: sessionOptions
            )
            try? session.setPreferredIOBufferDuration(latencyMode.preferredIOBufferDuration)

            // Section 1 (Phase 3) — explicit input preference honors
            // the user's Settings → Audio Routing choice.
            //   - automatic: legacy behaviour (prefer BT HFP if
            //     available, fall back to built-in).
            //   - iPhoneMic: HARD-force the built-in mic regardless
            //     of what headsets are connected. This is the fix
            //     for the "AirPods make translation choppy" report
            //     — the headset stays in A2DP high-quality
            //     playback mode because iOS doesn't need its mic.
            //   - headsetMic: opposite — explicitly prefer any
            //     wired/BT headset mic when one is available.
            applyInputPreferenceOnSessionQueue(session: session)

            // Phase 9L — activation-ordering fix. The
            // previous code applied the output preference
            // IMMEDIATELY after setActive(true), while the
            // AVAudioEngine wasn't yet producing samples.
            // Per Apple forum thread 737904, iOS may collapse
            // the route to the built-in speaker in this
            // window because the output graph is silent — A2DP
            // never gets a chance to commit.
            //
            // We now defer the output-preference enforcement
            // until AFTER the engine is built, the tap is
            // installed, and engine.start() returns. By then
            // the output node is producing buffers and the
            // A2DP route holds. See below where the deferred
            // call to applyOutputPreferenceOnSessionQueue
            // runs.
            try session.setActive(true, options: [])
            lastInputRouteDescription = currentInputRouteDescription()

            // Always rebuild the engine on start to discard any stale state
            // from a previous capture session.
            engine.stop()
            engine = AVAudioEngine()
            let inputNode = engine.inputNode
            hasReceivedFirstBuffer = false
            emptyBufferStreak = 0

            // Enable Acoustic Echo Cancellation on the input node BEFORE
            // any tap is installed and BEFORE the engine starts —
            // `setVoiceProcessingEnabled` rebuilds the node graph, so
            // calling it later would invalidate our tap.
            //
            // This is the modern (iOS 13+) replacement for the old
            // `.voiceChat` session-mode approach. It enables AEC,
            // noise suppression, and AGC on the input bus only — the
            // audio session itself stays on `.default`, so sample rate
            // (~48 kHz on most devices) and other format properties
            // are unaffected. That keeps STT happy.
            //
            // Phase 6A — Bluetooth-HFP routes (AirPods, BT headsets)
            // are EXCLUDED. Apple's voice-processing pipeline on HFP
            // has a documented misbehaviour where the AEC reference
            // tracks the headset's own playback echo so aggressively
            // that it eventually full-mutes the input bus — leaving
            // the engine running but every captured buffer is
            // all-zero PCM. From the watchdog's perspective audio
            // "still flows" (buffers arrive), but the upstream STT
            // never sees any signal and silently goes idle. This is
            // the root cause of the "translation stops after ~10s on
            // AirPods" bug. On HFP we accept the slight echo risk in
            // exchange for actual audio reaching the recogniser.
            //
            // Failure case (older devices, unusual audio routes) is
            // non-fatal: we proceed without AEC and log so the
            // diagnostic report shows what happened.
            let currentInputPortType = session.currentRoute.inputs.first?.portType
            let isBluetoothHFP = (currentInputPortType == .bluetoothHFP)
            if isBluetoothHFP {
                diagnosticSubject.send("Voice processing skipped — Bluetooth HFP route detected (\(session.currentRoute.inputs.first?.portName ?? "?")). Apple's AEC mutes mic on HFP; leaving processing OFF so STT sees real audio.")
            } else {
                do {
                    try inputNode.setVoiceProcessingEnabled(true)
                    diagnosticSubject.send("Voice processing (AEC + noise suppression + AGC) enabled on input node")
                } catch {
                    diagnosticSubject.send("Voice processing enable failed: \(error.localizedDescription) — continuing without AEC. Users on built-in speaker may hear feedback; recommend headphones.")
                }
            }

            // Read the actual format the input bus reports. We use this only
            // for diagnostics — the tap itself is installed with `format: nil`
            // so AVAudioEngine handles negotiation.
            let preTapFormat = inputNode.outputFormat(forBus: 0)
            diagnosticSubject.send("Pre-tap input format: \(Int(preTapFormat.sampleRate))Hz × \(preTapFormat.channelCount)ch common=\(preTapFormat.commonFormat.rawValue)")

            inputNode.removeTap(onBus: 0)
            inputNode.installTap(
                onBus: 0,
                bufferSize: latencyMode.bufferSize,
                format: nil
            ) { [weak self] buffer, _ in
                self?.process(buffer: buffer)
            }

            engine.prepare()
            try engine.start()
            isRunning = true

            // Phase 9L — NOW apply the output preference, with
            // the engine running and the output graph producing
            // buffers. iOS's A2DP commit will see live output
            // samples and hold the AirPods route. With NO
            // override-to-speaker for headphones/automatic, the
            // route stays on A2DP for AirPods playback.
            applyOutputPreferenceOnSessionQueue(session: session)
            routeChangeSubject.send(currentOutputRouteDescription())
            // Phase 9N diagnostic — surface the actual output
            // route ports right after override application so
            // we can see in the export exactly what iOS chose.
            let outputPorts = session.currentRoute.outputs
                .map { "\($0.portName)(\($0.portType.rawValue))" }
                .joined(separator: ", ")
            diagnosticSubject.send("Output route ports after engine.start(): [\(outputPorts.isEmpty ? "EMPTY" : outputPorts)]")

            // Phase 9O — Receiver fallback rescue. iOS defaults
            // `.playAndRecord` to `builtInReceiver` when neither
            // headphones nor A2DP are available, AND we removed
            // `.defaultToSpeaker` (Phase 9I) because it fought
            // A2DP. The receiver is useless for translation —
            // virtually inaudible. Rescue after 600 ms: if the
            // route is STILL receiver-only by then, the keep-
            // alive buffer (Phase 9N) couldn't commit A2DP
            // because no Bluetooth/wired headset is actually
            // available, and we should fall back to the loud
            // built-in speaker so the user hears the translation.
            //
            // The 600 ms delay is the empirical A2DP commit
            // window — Apple forum reports range from 50-500 ms,
            // we add ~100 ms safety margin. If A2DP DOES commit
            // in this window, the route shows BluetoothA2DP and
            // this rescue no-ops.
            let receiverRescueGeneration = routeRecoveryGeneration
            sessionQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self, self.isRunning else { return }
                // Bail if a route change recovery has fired in
                // the meantime — that path re-applies preference
                // and would race us.
                guard self.routeRecoveryGeneration == receiverRescueGeneration else { return }
                let session = AVAudioSession.sharedInstance()
                let outputs = session.currentRoute.outputs
                let receiverOnly = outputs.count == 1
                    && outputs.first?.portType == .builtInReceiver
                guard receiverOnly else {
                    let ports = outputs.map { $0.portName }.joined(separator: ", ")
                    self.diagnosticSubject.send("Receiver rescue skipped — route OK: [\(ports)]")
                    return
                }
                // Only override for .automatic and .headphones —
                // .iPhoneSpeaker is already on speaker, the
                // explicit .speaker case is handled in
                // applyOutputPreferenceOnSessionQueue.
                guard self.outputPreference != .iPhoneSpeaker else { return }
                do {
                    try session.overrideOutputAudioPort(.speaker)
                    self.diagnosticSubject.send("Receiver rescue triggered → forced speaker (no external route after 600ms)")
                } catch {
                    self.diagnosticSubject.send("Receiver rescue override failed: \(error.localizedDescription)")
                }
                self.routeChangeSubject.send(self.currentOutputRouteDescription())
            }

            let now = Date()
            lastAudioBufferDate = now
            lastNonSilentAudioDate = now
            lastCaptureStartedAt = now
            startAudioTapWatchdogOnSessionQueue()

            let postFormat = inputNode.outputFormat(forBus: 0)
            diagnosticSubject.send("Engine started. Route=\"\(lastInputRouteDescription)\" post-start format=\(Int(postFormat.sampleRate))Hz × \(postFormat.channelCount)ch latencyMode=\(latencyMode.displayName) bufferSize=\(latencyMode.bufferSize)")
            #if DEBUG
            print("[AudioCapture] Engine started. Route=\(lastInputRouteDescription) preFormat=\(preTapFormat) postFormat=\(postFormat)")
            #endif
        } catch {
            diagnosticSubject.send("startCapture FAILED: \(error.localizedDescription)")
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            throw AppError.audioSetupFailed(error.localizedDescription)
        }
    }

    /// String description of the current mic permission state, suitable for
    /// the diagnostics report.
    private func currentRecordPermissionDescription() -> String {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return "granted"
            case .denied: return "DENIED"
            case .undetermined: return "undetermined"
            @unknown default: return "unknown"
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted: return "granted"
            case .denied: return "DENIED"
            case .undetermined: return "undetermined"
            @unknown default: return "unknown"
            }
        }
    }

    private func currentInputDescription(session: AVAudioSession) -> String {
        guard let inputs = session.availableInputs, !inputs.isEmpty else { return "none" }
        return inputs.map { "\($0.portName)(\($0.portType.rawValue))" }.joined(separator: ", ")
    }

    private func stopCaptureOnSessionQueue() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        audioTapWatchdogWorkItem?.cancel()
        audioTapWatchdogWorkItem = nil
        routeRecoveryGeneration &+= 1

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            // Swallow: deactivation can fail when something else (e.g. the
            // realtime playback engine) is still using the session.
        }
    }

    // MARK: - Notification handlers

    private func observeAudioSessionNotifications() {
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .sink { [weak self] notification in
                self?.handleInterruption(notification)
            }
            .store(in: &notificationCancellables)

        NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)
            .sink { [weak self] _ in
                self?.handleMediaServicesReset()
            }
            .store(in: &notificationCancellables)

        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { [weak self] notification in
                self?.handleRouteChange(notification)
            }
            .store(in: &notificationCancellables)
    }

    private func handleRouteChange(_ notification: Notification) {
        let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = reasonValue.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        routeChangeSubject.send(currentOutputRouteDescription())

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.lastInputRouteDescription = self.currentInputRouteDescription()
            guard self.isRunning else { return }

            // Phase 9Q — release speaker override on every new
            // external device. The 1.5 s self-trigger window
            // (below) used to swallow `newDeviceAvailable`
            // events that fire shortly after `setActive(true)`,
            // including the one iOS posts when A2DP finally
            // commits to AirPods. Combined with Phase 9O's
            // receiver rescue, that meant the speaker override
            // got locked in BEFORE iOS could route to AirPods,
            // and the AirPods-becoming-available event then
            // got suppressed and never released the override.
            //
            // The override release is cheap (no engine
            // restart), safe to do in the suppression window,
            // and only fires when the user's preference isn't
            // explicit `.iPhoneSpeaker` (which we MUST respect).
            if reason == .newDeviceAvailable,
               self.outputPreference != .iPhoneSpeaker {
                let externalPortTypes: Set<AVAudioSession.Port> = [
                    .bluetoothA2DP, .bluetoothHFP, .bluetoothLE,
                    .headphones, .headsetMic, .usbAudio,
                    .carAudio, .airPlay, .HDMI
                ]
                let session = AVAudioSession.sharedInstance()
                let availExternal = (session.availableInputs ?? [])
                    .contains { externalPortTypes.contains($0.portType) }
                let routeExternal = session.currentRoute.outputs
                    .contains { externalPortTypes.contains($0.portType) }
                if availExternal || routeExternal {
                    do {
                        try session.overrideOutputAudioPort(.none)
                        self.diagnosticSubject.send("External device available — released any speaker override so iOS can route there")
                    } catch {
                        self.diagnosticSubject.send("Speaker-override release failed: \(error.localizedDescription)")
                    }
                }
            }

            // Suppress self-triggered route changes. iOS posts a route-change
            // notification for `.categoryChange` and `.routeConfigurationChange`
            // immediately after our own `setCategory` + `setActive` calls.
            // If we react to those by restarting the engine, we end up in a
            // feedback loop where the tap never gets a chance to fire.
            let sinceLastStart = Date().timeIntervalSince(self.lastCaptureStartedAt)
            if sinceLastStart < self.routeChangeSelfTriggerSuppressionSeconds {
                self.diagnosticSubject.send("Route change suppressed (self-trigger window): reason=\(reason.map { String(describing: $0) } ?? "nil"), sinceStart=\(String(format: "%.2f", sinceLastStart))s")
                return
            }

            // Only react to route changes that genuinely require us to rebuild
            // the audio graph — i.e. a device was physically attached or
            // removed. Category changes and route-configuration changes are
            // almost always our own doing.
            switch reason {
            case .newDeviceAvailable, .oldDeviceUnavailable:
                self.diagnosticSubject.send("Route change recovery: reason=\(reason.map { String(describing: $0) } ?? "nil")")
                self.scheduleRouteChangeRecoveryOnSessionQueue()
            default:
                self.diagnosticSubject.send("Route change ignored: reason=\(reason.map { String(describing: $0) } ?? "nil")")
            }
        }
    }

    /// Coalesce a storm of route-change notifications into a single recovery.
    /// We bump a generation counter and only the last scheduled recovery
    /// performs the actual restart, so quick Bluetooth flaps don't cause
    /// concurrent restarts.
    private func scheduleRouteChangeRecoveryOnSessionQueue() {
        routeRecoveryGeneration &+= 1
        let generation = routeRecoveryGeneration

        // Tear down the engine immediately so the next buffer doesn't arrive
        // through a stale node graph.
        audioTapWatchdogWorkItem?.cancel()
        audioTapWatchdogWorkItem = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false

        sessionQueue.asyncAfter(deadline: .now() + Constants.Audio.routeChangeDebounceSeconds) { [weak self] in
            guard let self = self else { return }
            guard self.routeRecoveryGeneration == generation else { return }
            do {
                try self.startCaptureOnSessionQueue()
            } catch {
                self.interruptionSubject.send(.mediaServicesReset)
            }
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch type {
        case .began:
            stopCapture()
            interruptionSubject.send(.began)
        case .ended:
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            interruptionSubject.send(.ended(shouldResume: options.contains(.shouldResume)))
        @unknown default:
            break
        }
    }

    private func handleMediaServicesReset() {
        stopCapture()
        interruptionSubject.send(.mediaServicesReset)
    }

    // MARK: - Tap processing

    private func process(buffer: AVAudioPCMBuffer) {
        if buffer.frameLength == 0 {
            // Some routes (notably AirPods just after a route change) deliver
            // a few empty buffers before real audio arrives. We only treat
            // this as a problem if it persists.
            emptyBufferStreak += 1
            if emptyBufferStreak == 10 {
                diagnosticSubject.send("Tap fired 10 consecutive empty buffers — audio path may be silent.")
            }
            return
        }
        emptyBufferStreak = 0

        if !hasReceivedFirstBuffer {
            hasReceivedFirstBuffer = true
            let format = buffer.format
            diagnosticSubject.send("First audio buffer received: \(buffer.frameLength) frames, \(Int(format.sampleRate))Hz, \(format.channelCount)ch, common=\(format.commonFormat.rawValue)")
            #if DEBUG
            print("[AudioCapture] First buffer: frames=\(buffer.frameLength) format=\(format)")
            #endif
        }

        let now = Date()
        lastAudioBufferDate = now

        // Apply input gain in-place on the float channel data BEFORE
        // we calculate levels OR convert to Int16. Doing it here:
        //   * makes the level meter reflect the post-gain signal so
        //     the waveform shows what the provider actually receives
        //   * keeps the gain transparent to downstream code
        //   * lets us hard-clip into [-1.0, 1.0] to prevent the
        //     Int16 conversion from wrapping loud samples into noise
        if inputGain > 1.001, let channels = buffer.floatChannelData {
            let gain = inputGain
            let frameCount = Int(buffer.frameLength)
            for channel in 0..<Int(buffer.format.channelCount) {
                let ptr = channels[channel]
                for frame in 0..<frameCount {
                    let amplified = ptr[frame] * gain
                    // Hard-clip to ±1 — anything beyond would wrap
                    // around in Int16 conversion (sounds like a
                    // crackle / pop).
                    ptr[frame] = max(-1.0, min(1.0, amplified))
                }
            }
        }

        let levels = calculateLevels(from: buffer)
        let avgRMS = levels.reduce(0, +) / Float(max(levels.count, 1))
        let peakLevel: Float = levels.max() ?? 0
        if avgRMS > 0.015 {
            lastNonSilentAudioDate = now
        }

        // Phase 9B — telemetry feed. Aggregates per-buffer
        // numbers into a 2 s sliding window, runs the VAD state
        // machine, and the AVAudioEngine-buffer-sanity counter.
        recordTelemetry(now: now, avgRMS: avgRMS, peak: peakLevel)

        // Use the buffer's actual format for conversion. With `format: nil`
        // on the tap, this is whatever the engine handed us — could differ
        // from what we read at start time if the route changed mid-tap.
        if let data = converter.convert(buffer: buffer, from: buffer.format) {
            audioDataSubject.send(data)
        }

        // Throttle audio level emissions to ~12 Hz. The tap runs at ~50 Hz on
        // most hardware; pushing every sample into SwiftUI causes the entire
        // view model graph to invalidate constantly.
        if now.timeIntervalSince(lastLevelEmissionAt) >= Constants.Audio.levelUpdateMinIntervalSeconds {
            lastLevelEmissionAt = now
            DispatchQueue.main.async { [weak self] in
                self?.audioLevelSubject.send(levels)
            }
        }
    }

    // MARK: - Watchdog

    private func startAudioTapWatchdogOnSessionQueue() {
        audioTapWatchdogWorkItem?.cancel()

        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.sessionQueue.async {
                guard self.isRunning else { return }
                let now = Date()
                let stalledDuration = now.timeIntervalSince(self.lastAudioBufferDate)
                let silentDuration = self.hasReceivedFirstBuffer
                    ? now.timeIntervalSince(self.lastNonSilentAudioDate)
                    : 0
                let engineRunning = self.engine.isRunning

                // Phase 6A — added `silentFor` to the tick so the
                // diagnostic report shows whether the issue is "no
                // buffers at all" (stalledFor) or "buffers arrive
                // but they're all zeros" (silentFor). The latter
                // is the AirPods-HFP gating signature.
                let session = AVAudioSession.sharedInstance()
                let stateMessage = "Watchdog tick: engine.isRunning=\(engineRunning), hasReceivedFirstBuffer=\(self.hasReceivedFirstBuffer), emptyBufferStreak=\(self.emptyBufferStreak), stalledFor=\(String(format: "%.1f", stalledDuration))s, silentFor=\(String(format: "%.1f", silentDuration))s, sessionActive=\(session.isOtherAudioPlaying ? "otherPlaying" : "ok"), inputRoute=\"\(self.currentInputRouteDescription())\""
                self.diagnosticSubject.send(stateMessage)
                #if DEBUG
                print("[AudioCapture] \(stateMessage)")
                #endif

                // Phase 6A — extended stall detection.
                //   * `engineDead` — AVAudioEngine reports !running
                //   * `bufferStalled` — no buffers arrived for ≥ N s
                //   * `silentStalled` — buffers arrived but every one
                //     was effectively zero (RMS below the silence
                //     threshold) for ≥ N s. This is the AirPods /
                //     Bluetooth-HFP gating case. Recovery is a route
                //     restart; iOS rebuilding the input bus usually
                //     unsticks the gated mic.
                let engineDead = !engineRunning
                let bufferStalled = stalledDuration > Constants.Audio.captureStalledRestartSeconds
                let silentStalled = silentDuration > Constants.Audio.captureSilentRestartSeconds
                if engineDead || bufferStalled || silentStalled {
                    self.diagnosticSubject.send("Watchdog: triggering route-change recovery (engineDead=\(engineDead), bufferStalled=\(bufferStalled), silentStalled=\(silentStalled))")
                    self.scheduleRouteChangeRecoveryOnSessionQueue()
                } else {
                    self.startAudioTapWatchdogOnSessionQueue()
                }
            }
        }

        audioTapWatchdogWorkItem = item
        sessionQueue.asyncAfter(deadline: .now() + 3, execute: item)
    }

    // MARK: - Phase 9B telemetry

    /// Aggregates per-buffer level data into the 2 s window,
    /// runs the VAD state machine, and the AVAudioEngine buffer
    /// sanity counter. Called from the tap on every buffer.
    ///
    /// All emitted log lines are prefixed `[audio-telem]`,
    /// `[vad]`, or `[audio-sanity]` so the diagnostic console
    /// can be `grep`-filtered cleanly during a stall hunt.
    private func recordTelemetry(now: Date, avgRMS: Float, peak: Float) {
        let route = lastInputRouteDescription

        // --- AVAudioEngine sanity ---------------------------
        // Engine.isRunning may still report true while the
        // input route is producing structurally-valid but
        // all-zero buffers (HFP mute, mid-route-change, etc.).
        // Count those and surface ONE log line on threshold.
        let bufferLooksDead = avgRMS == 0 && peak == 0
        if bufferLooksDead {
            consecutiveZeroPCMBuffers += 1
            if consecutiveZeroPCMBuffers == sanityZeroBufferThreshold {
                let engineState = engine.isRunning ? "engine.isRunning=true" : "engine.isRunning=false"
                let line = "[audio-sanity] zero-PCM streak of \(consecutiveZeroPCMBuffers) buffers — \(engineState) route=\"\(route)\""
                diagnosticSubject.send(line)
            }
        } else if consecutiveZeroPCMBuffers > 0 {
            // Recovered from a dead streak. Only surface
            // recovery if it was previously called out.
            if consecutiveZeroPCMBuffers >= sanityZeroBufferThreshold {
                diagnosticSubject.send("[audio-sanity] recovered after \(consecutiveZeroPCMBuffers) zero-PCM buffers — route=\"\(route)\"")
            }
            consecutiveZeroPCMBuffers = 0
        }

        // --- VAD state machine ------------------------------
        // 0.015 RMS matches the existing non-silent gate at
        // `lastNonSilentAudioDate` so the two stay in sync.
        let isSpeaking = avgRMS > 0.015
        switch (vadState, isSpeaking) {
        case (.silent, true):
            vadState = .speaking
            diagnosticSubject.send("[vad] silent→speaking rms=\(String(format: "%.4f", avgRMS)) peak=\(String(format: "%.4f", peak)) route=\"\(route)\"")
        case (.speaking, false):
            // Hysteresis: only flip back to silent if we've
            // had no signal for >300 ms — otherwise normal
            // word-boundary gaps cause flapping in the log.
            if now.timeIntervalSince(lastNonSilentAudioDate) > 0.3 {
                vadState = .silent
                diagnosticSubject.send("[vad] speaking→silent route=\"\(route)\"")
            }
        default:
            break
        }

        // --- 2 s level window aggregator --------------------
        if levelWindowStartedAt == .distantPast {
            levelWindowStartedAt = now
        }
        levelWindowMaxRMS = max(levelWindowMaxRMS, avgRMS)
        levelWindowMaxPeak = max(levelWindowMaxPeak, peak)
        levelWindowSumRMS += Double(avgRMS)
        levelWindowBufferCount += 1

        let elapsed = now.timeIntervalSince(levelWindowStartedAt)
        if elapsed >= levelWindowSeconds {
            let avgRMSDuringWindow: Double = levelWindowBufferCount > 0
                ? levelWindowSumRMS / Double(levelWindowBufferCount)
                : 0
            let line = String(format:
                "[audio-telem] window=%.1fs rmsAvg=%.4f rmsMax=%.4f peakMax=%.4f buffers=%d route=\"%@\" vad=%@",
                elapsed,
                avgRMSDuringWindow,
                Double(levelWindowMaxRMS),
                Double(levelWindowMaxPeak),
                levelWindowBufferCount,
                route,
                vadState.rawValue)
            diagnosticSubject.send(line)
            levelWindowStartedAt = now
            levelWindowMaxRMS = 0
            levelWindowMaxPeak = 0
            levelWindowSumRMS = 0
            levelWindowBufferCount = 0
        }
    }

    // MARK: - Level calculation

    private func calculateLevels(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return [0, 0, 0, 0, 0] }

        let rms: Float
        if let channelData = buffer.floatChannelData?[0] {
            let samples = UnsafeBufferPointer(start: channelData, count: frameLength)
            rms = sqrt(samples.reduce(Float(0)) { $0 + ($1 * $1) } / Float(frameLength))
        } else if let channelData = buffer.int16ChannelData?[0] {
            let samples = UnsafeBufferPointer(start: channelData, count: frameLength)
            rms = sqrt(samples.reduce(Float(0)) { partial, sample in
                let normalized = Float(sample) / 32768.0
                return partial + (normalized * normalized)
            } / Float(frameLength))
        } else if let channelData = buffer.int32ChannelData?[0] {
            let samples = UnsafeBufferPointer(start: channelData, count: frameLength)
            rms = sqrt(samples.reduce(Float(0)) { partial, sample in
                let normalized = Float(sample) / Float(Int32.max)
                return partial + (normalized * normalized)
            } / Float(frameLength))
        } else {
            return [0, 0, 0, 0, 0]
        }

        let db = 20 * log10(max(rms, 0.0001))
        let normalized = pow(max(0, min(1, (db + 68) / 46)), 0.62)

        return (0..<5).map { index in
            let phase = Float(index) / 4.0
            let wave = sin(phase * .pi * 2 + normalized * .pi) * 0.5 + 0.5
            return min(1, normalized * (0.45 + wave * 0.9))
        }
    }
}
