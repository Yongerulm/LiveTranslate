import Foundation
import Combine
import CryptoKit

// NOTE on file name: the file is still named `IFlytekRTASRService.swift`
// because Xcode's pbxproj already references it under that path. The
// CLASS inside has been renamed to `IFlytekISTService` after the
// research phase revealed that what iFLYTEK Global calls "Real-time
// ASR" is in fact the IST (Interactive Speech Translation) endpoint —
// NOT the China-mainland RTASR. A future cleanup pass can rename the
// file too; for now this keeps the project build configuration
// untouched.

/// iFLYTEK IST (Interactive Speech Translation) WebSocket client.
///
/// Continuous-streaming Chinese ASR on the Singapore region —
/// replaces the failed IAT-as-meeting-ASR experiment. Designed for
/// SpeechKey's primary use case: Chinese supplier meetings up to
/// 5 hours long without rotation.
///
/// ## Why IST and not the China-mainland RTASR?
///
/// The two products share marketing ("Real-time ASR") but differ
/// technically. The user's iFLYTEK Global account exposes IST,
/// not RTASR. IST uses the same HMAC-SHA256 signing as IAT (which
/// SpeechKey already has working), making integration a copy +
/// reconfigure rather than a new signing flow.
///
/// ## Protocol summary
///
/// ### Connection
/// ```
/// wss://ist-api-sg.xf-yun.com/v2/ist
///   ?authorization=<base64(authorization_origin)>
///   &date=<URL_encoded_RFC1123>
///   &host=<URL_encoded_host>
/// ```
///
/// `authorization_origin` is itself a string of the form:
/// ```
/// api_key="<APIKey>", algorithm="hmac-sha256",
///         headers="host date request-line",
///         signature="<base64(HMAC_SHA256(secret, signature_origin))>"
/// ```
/// with `signature_origin = "host: <host>\ndate: <date>\nGET /v2/ist HTTP/1.1"`.
///
/// ### Frame protocol
/// All frames are JSON. Audio is base64 inside `data.audio`.
///
/// First frame (handshake confirmation):
/// ```json
/// {
///   "common":   { "app_id": "<APPID>" },
///   "business": { "language": "zh_en", "accent": "mandarin",
///                 "domain": "ist_hy", "dwa": "wpgs" },
///   "data":     { "status": 0, "format": "audio/L16;rate=16000",
///                 "encoding": "raw", "audio": "<base64 PCM>" }
/// }
/// ```
///
/// Middle frames: `data.status = 1`.
/// Last frame:    `data.status = 2`.
///
/// ### Responses
/// Server replies with `code, message, sid, context_id, data.result`.
/// When `business.dwa = "wpgs"` (which we always set), results
/// carry `data.result.pgs`:
///   * `"apd"` — append to previous result
///   * `"rpl"` — replace previous result range `rg = [start, end]`
/// `data.result.ls = true` marks the final-locked segment.
///
/// ## Lifecycle
///
/// `connect()` → many `sendAudio(_:)` → optional `endStream()` →
/// `disconnect()`. The service auto-reconnects on transient
/// failures with exponential backoff.
///
/// Thread-safety: `@MainActor`. All delegate callbacks fire on the
/// main actor; internal scheduling uses `Task { @MainActor }`.
@MainActor
final class IFlytekISTService: NSObject {

    // MARK: - Public API

    weak var delegate: IFlytekISTServiceDelegate?

    private let appID: String
    private let apiKey: String
    private let apiSecret: String

    let diagnosticSubject = PassthroughSubject<String, Never>()

    /// `true` after the WebSocket TCP/TLS handshake completes AND
    /// the first audio frame has been sent. IST has no "started"
    /// ack like RTASR — the connection is usable as soon as the
    /// socket is open. We track this state for diagnostic purposes.
    private(set) var isReady: Bool = false

    // MARK: - Internals

    private var session: URLSession!
    private var task: URLSessionWebSocketTask?

    /// Pending audio for chunks that arrived before the socket
    /// finished its TLS handshake. Bounded to ~8 s.
    private var pendingAudio: [Data] = []
    private static let pendingAudioCap = 200

    /// True if we've already sent the first frame (status=0). The
    /// next outbound frame should be status=1 (middle).
    private var firstFrameSent: Bool = false

    /// Reconnect bookkeeping.
    private var reconnectAttempts: Int = 0
    private static let maxReconnectAttempts = 6
    /// Outstanding scheduled reconnect Task — cancelled on
    /// disconnect() so ghost reconnects after a deliberate teardown
    /// don't keep racing each other.
    private var pendingReconnect: Task<Void, Never>?
    /// `true` after `disconnect()` was called explicitly. Blocks
    /// scheduleReconnectIfNeeded from rearming the reconnect ladder
    /// when the network teardown that follows is just our own work.
    private var stopRequested: Bool = false

    /// Silence keep-alive timer. Fires every 8 s; if no audio has
    /// been sent in that window we emit a zero-PCM frame to stop
    /// the server's 10 s silence-disconnect.
    private var keepAliveTimer: Task<Void, Never>?
    private var lastAudioSentAt: Date = .distantPast

    /// Phase 6A — last time the IST server sent us any frame. Used
    /// by the keep-alive task to detect a half-dead WebSocket: if
    /// audio is being sent UP but no responses are coming DOWN for
    /// a long time, treat as broken and force reconnect. Without
    /// this check, `URLSessionWebSocketTask.receive` can block
    /// indefinitely on a NAT-timeout half-open socket, leaving the
    /// app silent forever even though the engine "is connected".
    private var lastServerMessageAt: Date = .distantPast
    private static let readSilentTimeoutSeconds: Double = 25.0
    /// Phase 9E — set to true once the early-warning gap line
    /// has been emitted for the current silent stretch; reset
    /// to false the next time the server sends a message.
    /// Prevents the keep-alive timer from spamming a warning
    /// every second during a 25 s stall.
    private var gapWarningEmitted: Bool = false

    /// Phase 6A #2 — once a send fails on the current socket, we
    /// know the task is dying. Flip this so subsequent sendAudio
    /// calls short-circuit into the queue instead of producing a
    /// burst of identical timeout-failure log entries (the "IST
    /// send failed × 100" symptom). Cleared on every successful
    /// reconnect.
    private var sendsFailing: Bool = false

    /// Phase 6A #2 — was this `connect()` call a reconnect or the
    /// very first session? On a RECONNECT we drop the queued audio
    /// (stale data piling up during the dead-socket window would
    /// otherwise be dumped at once into IST and produce garbage
    /// recognition). On a first connection we keep it, since users
    /// may briefly speak before the socket finishes handshaking.
    private var connectIsReconnect: Bool = false

    /// wpgs partial-result state. IST sends incremental edit ops
    /// (`apd` append / `rpl` replace range). We maintain the
    /// current partial buffer here and emit consolidated text to
    /// the delegate.
    ///
    /// IST groups segments by `sn` (segment number); each segment
    /// can be edited until it carries `ls = true` (lock).
    private var partialBySegment: [Int: String] = [:]

    /// Counter of audio frames sent. Logged every 50 frames so we
    /// can confirm send-side liveness in the diagnostic stream.
    private var framesSent: Int = 0

    init(appID: String, apiKey: String, apiSecret: String) {
        self.appID = appID
        self.apiKey = apiKey
        self.apiSecret = apiSecret
        super.init()
        let config = URLSessionConfiguration.default
        // Phase 6B fix — `timeoutIntervalForRequest` is the per-
        // packet receive timeout for an active session, NOT the
        // initial-connect timeout (despite the misleading name).
        // Setting this to 12 s killed the WS every time IST was
        // silent for 12 s (which is normal during user pauses,
        // because IST only sends data when it has recognition
        // results). Use a long ceiling here; our own keep-alive
        // and the Phase 6A liveness check enforce shorter dead-
        // socket detection.
        config.timeoutIntervalForRequest  = Constants.API.iflytekISTReceiveTimeoutSeconds
        config.timeoutIntervalForResource = 60 * 60 * 5 // 5h IST session ceiling
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    deinit {
        task?.cancel(with: .goingAway, reason: nil)
    }

    // MARK: - Connect

    func connect() {
        guard task == nil else {
            diag("connect() ignored — already connected")
            return
        }
        // A fresh connect() resets the explicit-stop flag so the
        // reconnect ladder is re-armed for the new session.
        stopRequested = false
        diag("IST connecting…")
        guard let url = buildSignedURL() else {
            diag("IST URL build failed")
            delegate?.istService(self, didFail: ISTError.urlBuildFailed)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = Constants.API.iflytekISTConnectTimeoutSeconds
        let t = session.webSocketTask(with: request)
        self.task = t
        firstFrameSent = false
        partialBySegment.removeAll(keepingCapacity: true)
        // Phase 6A — reset read-liveness baseline so the half-dead-
        // socket check doesn't fire on the new connection just
        // because the previous one had a stale timestamp.
        lastServerMessageAt = .distantPast
        gapWarningEmitted = false
        // Phase 6A #2 — fresh socket, fresh send state. Without
        // this clear the new task would be permanently muted
        // because we'd carry the previous task's "sends-failing"
        // flag forward.
        sendsFailing = false
        t.resume()
        receiveLoop()
        startKeepAliveTimer()
    }

    func disconnect() {
        diag("IST disconnect()")
        // Block any in-flight scheduled reconnect from firing AFTER
        // we've torn down — otherwise the ladder keeps reopening
        // sockets in the background. Cancel the queued task and set
        // the flag so future receive failures don't rearm.
        stopRequested = true
        pendingReconnect?.cancel()
        pendingReconnect = nil
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        // Send the final status=2 frame if possible so the server
        // can cleanly flush any pending recognition.
        if firstFrameSent {
            sendStatusFrame(status: 2, audio: Data())
        }
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isReady = false
        firstFrameSent = false
        pendingAudio.removeAll()
    }

    // MARK: - Audio I/O

    /// Hand the service one chunk of PCM16 mono 16 kHz audio.
    func sendAudio(_ pcm16: Data) {
        // Phase 6A #2 — fail-fast guard. Once the current task's
        // send started failing, every queued buffer hitting this
        // method would produce another "IST send failed" log line.
        // Drop new audio on the floor until the reconnect ladder
        // produces a fresh task; queueing it would also be wrong
        // because by the time we reconnect those buffers are stale.
        if sendsFailing {
            return
        }
        guard task != nil else {
            // Socket not up yet — queue.
            queueChunk(pcm16)
            return
        }
        // First frame is status=0 + common + business + data. Drain
        // queue first if there's any.
        if !firstFrameSent {
            flushPendingPlus(pcm16, asFirstFrame: true)
            return
        }
        // Subsequent frames are pure data.status=1.
        lastAudioSentAt = Date()
        sendStatusFrame(status: 1, audio: pcm16)
    }

    /// Tell the server we're done. SpeechKey calls this on user-
    /// initiated stop; on background-reconnect we just close the
    /// socket without flushing.
    func endStream() {
        guard task != nil else { return }
        diag("IST endStream — sending status=2")
        sendStatusFrame(status: 2, audio: Data())
    }

    // MARK: - Receive loop

    private func receiveLoop() {
        guard let task else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            Task { @MainActor in
                switch result {
                case .success(let message):
                    self.handle(message: message)
                    self.receiveLoop()
                case .failure(let error):
                    self.handleReceiveFailure(error)
                }
            }
        }
    }

    private func handle(message: URLSessionWebSocketTask.Message) {
        // Phase 6A — stamp read liveness BEFORE parsing. Even
        // malformed binary or parse-failing strings prove the
        // socket is alive on the read side; the keep-alive task's
        // half-dead-socket check should only fire on genuine
        // silence, not on noise.
        lastServerMessageAt = Date()
        // Phase 9E — reset the gap-warning flag so the NEXT
        // silent stretch can surface its own warning. Without
        // this we'd only ever log one warning per session.
        gapWarningEmitted = false
        switch message {
        case .string(let s):
            parseServerJSON(s)
        case .data(let d):
            // IST replies are JSON text; binary is unexpected.
            diag("IST received unexpected binary frame, \(d.count) bytes")
        @unknown default:
            break
        }
    }

    /// Parse one server JSON frame. Shape:
    /// ```json
    /// { "code": 0, "message": "success", "sid": "…",
    ///   "context_id": "…",
    ///   "data": { "status": 1, "result": {
    ///     "sn": 1, "ls": false, "pgs": "rpl"|"apd",
    ///     "rg": [start, end], "ws": [ { "cw": [ { "w": "…" } ] } ]
    ///   } } }
    /// ```
    private func parseServerJSON(_ s: String) {
        guard let raw = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            diag("IST: unparseable JSON: \(s.prefix(200))")
            return
        }

        // Log every server message during early debug — we need to
        // see whether the server is even ACK'ing our first frame.
        // Trim long messages so the diagnostic stream doesn't bloat.
        let snippet = String(s.prefix(300))
        diag("IST server msg: \(snippet)")

        // Error envelope?
        if let code = obj["code"] as? Int, code != 0 {
            let message = obj["message"] as? String ?? "(no message)"
            diag("IST server error code=\(code) message=\(message)")
            delegate?.istService(self, didReceiveServerError: String(code), desc: message)
            return
        }

        guard let data = obj["data"] as? [String: Any] else { return }
        let dataStatus = data["status"] as? Int ?? 1
        if dataStatus == 2 {
            // Server signals end-of-stream. Forward partials, mark
            // ready=false to stop further sends.
            diag("IST server end-of-stream (status=2)")
            isReady = false
            return
        }
        guard let result = data["result"] as? [String: Any] else { return }
        applyPartialUpdate(result)
    }

    /// Apply one result message and emit the appropriate transcript
    /// to the delegate.
    ///
    /// Two modes — `pgs` field presence is the discriminator:
    ///
    /// 1. **wpgs OFF (no `pgs` field)** — each `sn` segment is a
    ///    complete, independent finalized utterance. Emit
    ///    immediately as `isFinal=true` without accumulating;
    ///    the `partialBySegment` buffer is not used. This is the
    ///    common case for our current config (we don't request
    ///    `dwa=wpgs` until the console has it activated).
    ///
    /// 2. **wpgs ON (`pgs` present)** — server sends incremental
    ///    apd/rpl edits to a running partial. We accumulate per
    ///    `sn`, emit the consolidated string with `isFinal=ls`,
    ///    and only translate when `ls=true`.
    ///
    /// Without this branch the wpgs-off case never triggers a
    /// translation because `ls` stays false forever on independent
    /// finalized segments.
    private func applyPartialUpdate(_ result: [String: Any]) {
        let sn = result["sn"] as? Int ?? 0
        let ls = result["ls"] as? Bool ?? false
        let pgs = result["pgs"] as? String   // "apd" | "rpl" when wpgs ON
        let rg  = result["rg"] as? [Int]
        // `sub_end` (Phase 5C fix) — IST's per-phrase final
        // marker in wpgs mode. `ls` only flips to true at the
        // very end of the session; within a session, each
        // detected phrase boundary surfaces as `sub_end=true`
        // on the last partial of that phrase. Treat both as
        // "this segment is locked, fire MT".
        let subEnd = result["sub_end"] as? Bool ?? false
        let isFinal = ls || subEnd
        let text = extractText(from: result)
        guard !text.isEmpty else { return }

        if pgs == nil {
            // wpgs OFF path. Each sn is a standalone final.
            // Phase 6D — same leading-punctuation strip as the
            // wpgs-on path; IST sends `，` / `。` prefixes in both
            // modes.
            let cleaned = Self.stripLeadingSoftPunctuation(text)
            diag("IST segment sn=\(sn) final text=\"\(cleaned)\"")
            delegate?.istService(self, didReceiveTranscript: cleaned, isFinal: true)
            return
        }

        // wpgs ON path.
        switch pgs {
        case "apd":
            partialBySegment[sn] = text
        case "rpl":
            if let rg, rg.count == 2 {
                let (start, end) = (rg[0], rg[1])
                for k in start...end { partialBySegment.removeValue(forKey: k) }
            }
            partialBySegment[sn] = text
        default:
            partialBySegment[sn] = text
        }

        // Build consolidated transcript in sn order — joins all
        // still-live partials. After sub_end clears the buffer
        // (below), the next phrase starts fresh from an empty
        // map so phrases don't concatenate across boundaries.
        let rawConsolidated = partialBySegment
            .sorted(by: { $0.key < $1.key })
            .map(\.value)
            .joined()

        // Phase 6D — strip leading "soft" continuation punctuation.
        // IST often prefixes a freshly-locked segment with `，` or
        // `。` (Chinese comma / full-stop) as a phrase-break marker
        // following a VAD pause. Those characters aren't speech
        // content — they're IST's way of saying "new sentence
        // here" — but when the segment is sent to gpt-4o-mini the
        // model translates them literally, producing English
        // output like ", I need a short conversation" or
        // ". This is what they see". We trim them (and any
        // surrounding whitespace) before both the UI emit AND the
        // downstream MT call. Punctuation INSIDE the sentence is
        // preserved — only the leading run is touched.
        let consolidated = Self.stripLeadingSoftPunctuation(rawConsolidated)

        delegate?.istService(self, didReceiveTranscript: consolidated, isFinal: isFinal)

        if isFinal {
            diag("IST wpgs segment sn=\(sn) locked (sub_end=\(subEnd), ls=\(ls)), text=\"\(consolidated)\"")
            partialBySegment.removeAll(keepingCapacity: true)
        }
    }

    /// Set of characters IST emits as continuation markers at the
    /// start of a new locked segment. CJK comma + full-stop are the
    /// main offenders; we also strip the ASCII equivalents in case
    /// the recogniser mixed in English-style punctuation, and any
    /// surrounding whitespace.
    private static let softLeadingPunctuation: Set<Character> = [
        "，", "。", "、", "；", "：",   // CJK
        ",", ".", ";", ":",             // ASCII equivalents
        " ", "\t", "\u{00A0}"           // whitespace including NBSP
    ]

    private static func stripLeadingSoftPunctuation(_ text: String) -> String {
        var idx = text.startIndex
        while idx < text.endIndex, softLeadingPunctuation.contains(text[idx]) {
            idx = text.index(after: idx)
        }
        return String(text[idx...])
    }

    /// Walk `result.ws[].cw[].w` and concatenate to a plain string.
    private func extractText(from result: [String: Any]) -> String {
        guard let ws = result["ws"] as? [[String: Any]] else { return "" }
        var out = ""
        for word in ws {
            guard let cw = word["cw"] as? [[String: Any]] else { continue }
            for cwItem in cw {
                if let w = cwItem["w"] as? String {
                    out.append(w)
                }
            }
        }
        return out
    }

    private func handleReceiveFailure(_ error: Error) {
        diag("IST receive failure: \(error.localizedDescription)")
        delegate?.istService(self, didFail: error)
        isReady = false
        task = nil
        firstFrameSent = false
        scheduleReconnectIfNeeded()
    }

    // MARK: - Reconnect

    private func scheduleReconnectIfNeeded() {
        // Explicit teardown wins — don't rearm.
        guard !stopRequested else {
            diag("IST reconnect skipped (stopRequested)")
            return
        }
        reconnectAttempts += 1
        guard reconnectAttempts <= Self.maxReconnectAttempts else {
            diag("IST reconnect attempts exhausted (\(reconnectAttempts))")
            delegate?.istServiceDidExhaustReconnects(self)
            return
        }
        let base = pow(2.0, Double(reconnectAttempts - 1)) * 0.5
        let jitter = Double.random(in: 0...0.4)
        let delay = min(base + jitter, 16.0)
        diag("IST reconnect in \(String(format: "%.1f", delay))s (attempt \(reconnectAttempts))")
        // Cancel any previously scheduled reconnect so we don't pile
        // them up under flaky network conditions.
        pendingReconnect?.cancel()
        pendingReconnect = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.pendingReconnect = nil
            // Phase 6A #2 — flag this as a RECONNECT so the
            // first-frame handler drops the stale audio queue
            // instead of dumping it into the fresh session.
            self?.connectIsReconnect = true
            self?.connect()
        }
    }

    // MARK: - Frame sending

    /// Send a status-coded JSON frame. status=0 includes the
    /// `common` + `business` blocks; status=1 / 2 send only `data`.
    private func sendStatusFrame(status: Int, audio: Data) {
        guard let task else { return }
        var data: [String: Any] = [
            "status":   status,
            "format":   "audio/L16;rate=16000",
            "encoding": "raw"
        ]
        if !audio.isEmpty {
            data["audio"] = audio.base64EncodedString()
        } else {
            data["audio"] = ""
        }

        var payload: [String: Any] = ["data": data]
        if status == 0 {
            payload["common"]   = ["app_id": appID]
            // Phase 5C — turn on dwa=wpgs for streaming partials.
            // IST emits incremental apd/rpl edits every 200-400 ms
            // instead of waiting for VAD-detected segment finals.
            // The result handler already supports the apd/rpl
            // semantics (see applyPartialUpdate), so we just need
            // to ask the server to send them. Final emission still
            // happens via ls=true on the last partial of a segment.
            //
            // Console activation: ist_open / mandarin works without
            // any extra config on our appid. If the account
            // doesn't have wpgs entitlement we'll see code 10163 or
            // similar and can fall back; for now optimistic-on is
            // worth the typical 2-4 s latency cut per segment.
            payload["business"] = [
                "language": "zh_cn",       // Chinese Mandarin (basic — always available)
                "accent":   "mandarin",
                "domain":   "ist_open",    // basic engine (always available)
                "dwa":      "wpgs"         // word-partial-grain-stream → live partials
            ]
            diag("IST first frame: lang=zh_cn domain=ist_open dwa=wpgs audio=\(audio.count)B")
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            diag("IST: failed to serialize frame status=\(status)")
            return
        }
        task.send(.string(jsonString)) { [weak self] error in
            if let error {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Phase 6A #2 — log ONE failure then go quiet
                    // for this socket. Subsequent in-flight sends
                    // on the dying task would all fail with the
                    // same timeout and bury the diagnostic stream
                    // (the "× 100" log spam was this code path).
                    if !self.sendsFailing {
                        self.sendsFailing = true
                        self.diag("IST send failed (status=\(status)): \(error.localizedDescription) — pausing further sends until reconnect")
                    }
                }
            }
        }
        framesSent &+= 1
        if framesSent == 1 || framesSent == 50 || framesSent % 250 == 0 {
            diag("IST frames sent: \(framesSent)")
        }
        if status == 0 {
            firstFrameSent = true
            isReady = true
            reconnectAttempts = 0
            lastAudioSentAt = Date()
            delegate?.istServiceDidStart(self)
            // Phase 6A #2 — drain queued audio ONLY on a brand-new
            // session, never on a reconnect. On reconnect the
            // queue contains audio captured DURING the dead-socket
            // window (could be 8+ seconds depending on how long
            // the receive-timeout took to fire). Dumping all of
            // that into the fresh IST session as back-to-back
            // status=1 frames blows past IST's real-time alignment
            // and wpgs partials get fed nonsense, producing the
            // "IST connected but no recognition" symptom from the
            // bug report. Drop it; the user will continue speaking
            // and the fresh stream will pick up cleanly.
            if connectIsReconnect {
                if !pendingAudio.isEmpty {
                    diag("IST first frame after reconnect — dropping \(pendingAudio.count) stale queued chunks to keep real-time alignment")
                }
                pendingAudio.removeAll()
            } else {
                for chunk in pendingAudio {
                    lastAudioSentAt = Date()
                    sendStatusFrame(status: 1, audio: chunk)
                }
                pendingAudio.removeAll()
            }
            // Reset reconnect flag so the NEXT first-frame won't
            // be classified as a reconnect (only a second connect
            // call after a teardown should drop the queue).
            connectIsReconnect = false
        } else if status == 1 {
            lastAudioSentAt = Date()
        }
    }

    private func queueChunk(_ pcm16: Data) {
        if pendingAudio.count >= Self.pendingAudioCap {
            pendingAudio.removeFirst()
        }
        pendingAudio.append(pcm16)
    }

    private func flushPendingPlus(_ pcm16: Data, asFirstFrame: Bool) {
        // We have a connected socket, no first frame sent yet.
        // Send THIS chunk as the first frame, then any queued
        // chunks as middle frames.
        if asFirstFrame {
            sendStatusFrame(status: 0, audio: pcm16)
        }
    }

    // MARK: - Keep-alive

    /// Start a 1-Hz timer that, if we haven't sent audio in the
    /// last `iflytekISTSilenceKeepAliveSeconds`, emits a frame of
    /// zeroed PCM to avoid the server's 10-second silence close.
    private func startKeepAliveTimer() {
        keepAliveTimer?.cancel()
        keepAliveTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                guard self.firstFrameSent, self.task != nil else { continue }
                let elapsed = Date().timeIntervalSince(self.lastAudioSentAt)
                if elapsed >= Constants.API.iflytekISTSilenceKeepAliveSeconds {
                    self.diag("IST keep-alive (silence \(String(format: "%.1f", elapsed))s)")
                    self.sendStatusFrame(
                        status: 1,
                        audio: Data(count: Constants.API.iflytekISTFrameBytes)
                    )
                }

                // Phase 6A — read-side liveness check. If we've
                // been sending audio but the server hasn't said
                // anything for `readSilentTimeoutSeconds`, the
                // socket is half-dead (NAT timeout, server hung,
                // BT-HFP-throttled link). `task.receive` would
                // block forever on this state, so we force-fail
                // the receive path which arms the reconnect
                // ladder. No-op if we've genuinely just started
                // (lastServerMessageAt is .distantPast then but
                // firstFrameSent guards us against treating that
                // as a stall before any server message can arrive).
                let readSilence = Date().timeIntervalSince(self.lastServerMessageAt)
                let armed = self.lastServerMessageAt > .distantPast
                // Phase 9E — early-warning IST gap watchdog.
                // The 25 s reconnect (below) is too coarse for
                // debugging — a stall is over by the time it
                // triggers. Fire ONE warning at 3 s of server
                // silence so the user sees the freeze start in
                // the export. Reset on the next server message
                // (see `handleReceived`/`lastServerMessageAt`).
                if armed,
                   readSilence > Constants.API.iflytekISTGapWarningSeconds,
                   !self.gapWarningEmitted {
                    self.gapWarningEmitted = true
                    self.diag("[ws-gap] IST server silent for \(String(format: "%.1f", readSilence))s while audio still flowing")
                }
                if armed, readSilence > Self.readSilentTimeoutSeconds {
                    self.diag("IST read silence \(String(format: "%.1f", readSilence))s — forcing reconnect (socket appears half-dead)")
                    self.handleReceiveFailure(
                        NSError(domain: "IFlytekIST",
                                code: -1001,
                                userInfo: [NSLocalizedDescriptionKey: "Read-side silence timeout (\(Int(readSilence))s)"])
                    )
                    return  // exit the keep-alive task — reconnect ladder takes over
                }
            }
        }
    }

    // MARK: - URL builder (HMAC-SHA256 signing)

    private func buildSignedURL() -> URL? {
        let host = Constants.API.iflytekISTHost
        let path = Constants.API.iflytekISTPath
        let date = rfc1123Date(Date())

        let signatureOrigin = "host: \(host)\ndate: \(date)\nGET \(path) HTTP/1.1"
        guard let signatureBase64 = hmacSHA256Base64(signatureOrigin, secret: apiSecret) else {
            return nil
        }

        let authorizationOrigin = "api_key=\"\(apiKey)\", algorithm=\"hmac-sha256\", headers=\"host date request-line\", signature=\"\(signatureBase64)\""
        guard let authData = authorizationOrigin.data(using: .utf8) else { return nil }
        let authorizationBase64 = authData.base64EncodedString()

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

    private func rfc1123Date(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }

    private func hmacSHA256Base64(_ message: String, secret: String) -> String? {
        guard let secretData = secret.data(using: .utf8),
              let messageData = message.data(using: .utf8) else { return nil }
        let key = SymmetricKey(data: secretData)
        let mac = HMAC<SHA256>.authenticationCode(for: messageData, using: key)
        return Data(mac).base64EncodedString()
    }

    private func diag(_ message: String) {
        diagnosticSubject.send(message)
    }
}

// MARK: - URLSessionWebSocketDelegate

extension IFlytekISTService: URLSessionWebSocketDelegate {
    nonisolated func urlSession(_ session: URLSession,
                                webSocketTask: URLSessionWebSocketTask,
                                didOpenWithProtocol protocolName: String?) {
        Task { @MainActor [weak self] in
            self?.diag("IST WebSocket opened — first audio frame will carry handshake payload")
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                webSocketTask: URLSessionWebSocketTask,
                                didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                                reason: Data?) {
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "(no reason)"
        Task { @MainActor [weak self] in
            self?.diag("IST WebSocket closed: code=\(closeCode.rawValue) reason=\(reasonText)")
            self?.isReady = false
            self?.firstFrameSent = false
            self?.task = nil
            self?.scheduleReconnectIfNeeded()
        }
    }
}

// MARK: - Delegate protocol + errors

protocol IFlytekISTServiceDelegate: AnyObject {
    func istServiceDidStart(_ service: IFlytekISTService)
    func istService(_ service: IFlytekISTService,
                    didReceiveTranscript text: String,
                    isFinal: Bool)
    func istService(_ service: IFlytekISTService,
                    didReceiveServerError code: String,
                    desc: String)
    func istService(_ service: IFlytekISTService, didFail error: Error)
    func istServiceDidExhaustReconnects(_ service: IFlytekISTService)
}

enum ISTError: Error, LocalizedError {
    case urlBuildFailed
    case missingCredentials

    var errorDescription: String? {
        switch self {
        case .urlBuildFailed:       return "Could not build IST signed URL."
        case .missingCredentials:   return "iFLYTEK credentials are missing."
        }
    }
}

// MARK: - Compatibility shims
//
// The Phase 2 dispatch code in `IFlytekRealtimeService` was written
// against the old `IFlytekRTASRService` + `IFlytekRTASRServiceDelegate`
// names. To avoid touching every call site, re-export the new IST
// types under those legacy names. The shim is one-line per type
// and can be deleted in a future cleanup once call sites are renamed.

typealias IFlytekRTASRService = IFlytekISTService
typealias IFlytekRTASRServiceDelegate = IFlytekISTServiceDelegate
