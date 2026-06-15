import Foundation
import Combine

/// Cheap-mode OpenAI pipeline: `gpt-4o-mini-transcribe` for STT,
/// `gpt-4o-mini` for translation, iOS' AVSpeechSynthesizer for voice
/// output (handled outside this service by `SpeechOutputService`).
///
/// Why this exists alongside `OpenAIRealtimeService`:
///   * The realtime translations websocket bills ~$0.30/min of audio.
///   * This text pipeline bills ~$0.005/min (60× cheaper) at the cost
///     of ~1–2 s of per-utterance latency instead of sub-second
///     realtime streaming.
///
/// Architecturally identical to `GroqRealtimeService`:
///   * On-device VAD chops the mic stream into utterance-sized chunks.
///   * Each utterance is uploaded as WAV to `/v1/audio/transcriptions`.
///   * The recognized source text is forwarded to `/v1/chat/completions`
///     (`gpt-4o-mini`) with a strict translation system prompt; the
///     translated text streams back via SSE token-by-token.
///   * Recognized + translated text flow through the same delegate
///     callbacks the rest of the app already understands; iOS TTS
///     handles spoken output if the user enabled it.
///
/// Credentials reuse the OpenAI Keychain slot — see
/// `KeychainHelper.accountName(for:)` for the slot-sharing rule.
final class OpenAITranscribeService: NSObject, RealtimeTranslationProvider {

    let providerID: RealtimeProviderID = .openAITranscribe

    weak var delegate: RealtimeTranslationDelegate?
    private(set) var targetLanguageCode: String
    private(set) var sessionIdentity = UUID()
    private var sourceLanguageCode: String = "en"

    // Credentials.
    private var apiKey: String?

    // Connection state — HTTP-only, so "connected" means "we have a
    // valid API key and are ready to send the first request". The
    // explicit phase machine is kept so UI badges, error banners, and
    // diagnostics behave the same as for every other provider.
    private var phase: Phase = .idle
    private var chinaNetworkModeEnabled = false   // OpenAI has no China endpoint; field exists for protocol parity.
    private var outputVoiceID: String = "system-default"   // For protocol parity; iOS TTS picks the actual voice.

    // PCM accumulator + VAD state (same shape as Groq).
    private var pcmBuffer = Data()
    private var consumedSamples: Int = 0
    private var trailingSilenceSamples: Int = 0
    private var sawSpeechThisUtterance: Bool = false

    private var receivedTranscriptDeltas = 0
    private var sentUtterances = 0
    private var droppedUtterances = 0

    /// Dedup guard for translated output (mirrors Groq / iFLYTEK).
    private var lastDeliveredNormalized: String = ""
    /// Dedup guard for the *recognized* (STT) output before we hit the
    /// MT step. Transcription models occasionally hallucinate a
    /// verbatim repeat of the previous turn on near-silent audio; this
    /// catches it before we pay for a second translation call AND
    /// before the duplicate text reaches the UI.
    private var lastRecognizedNormalized: String = ""
    private var lastRecognizedAt = Date.distantPast
    private let recognizedDedupWindowSeconds: TimeInterval = 8

    private let serialQueue = DispatchQueue(label: "com.speechkey.openai-transcribe")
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

    /// Voice selection is a UI-only setting for this provider — iOS
    /// AVSpeechSynthesizer picks the actual voice based on the target
    /// language. Stored for protocol parity so the settings UI's "Voice"
    /// row has somewhere to round-trip.
    func setVoice(_ voice: String) {
        serialQueue.async { [weak self] in
            self?.outputVoiceID = voice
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
            guard let key = self.apiKey, !key.isEmpty else {
                self.emit(state: .invalidAPIKey)
                self.emit(error: .apiKeyMissing)
                return
            }
            self.sessionIdentity = UUID()
            self.phase = .connected
            self.emit(state: .connected)
            self.emit(didConnect: ())
            self.publishHealth(quality: .good, event: "OpenAI Cheap ready", force: true)
            self.diagnosticSubject.send("OpenAI Cheap connected (stt=\(Constants.API.openAITranscribeSTTModel), mt=\(Constants.API.openAITranscribeChatModel))")
        }
    }

    func disconnect() {
        serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.phase = .idle
            self.resetUtteranceBuffer()
            self.emit(state: .idle)
            self.emit(disconnect: nil)
            self.publishHealth(quality: .offline, event: "OpenAI Cheap disconnected", force: true)
        }
    }

    func sendAudioData(_ data: Data) {
        // Resample to 16 kHz (the rate the transcription model expects)
        // before buffering. Keeps payload size small and predictable.
        guard let resampled = converter.resamplePCM16Mono(
            data,
            from: Constants.Audio.sampleRate,
            to: Constants.API.openAITranscribeInputSampleRate
        ) else { return }

        serialQueue.async { [weak self] in
            guard let self = self else { return }
            // Accept audio even while we're not in the .connected
            // phase yet — for a stateless HTTP service "connected"
            // is really just "config validated, key present". The
            // first POST goes out when VAD finds an utterance
            // boundary, by which time the key check has long
            // completed.
            //
            // Previously this dropped the user's first few seconds
            // of speech because OpenAI-Cheap's phase doesn't go
            // .connected until the first health probe round-trips
            // — typically 1–3 s after the user taps Start.
            self.appendAndRunVAD(resampled)
        }
    }

    func refreshSession(reason: String) {
        // Stateless HTTP — nothing to refresh server-side. Flush the
        // currently-buffered utterance so the next sentence starts
        // cleanly after a drift trigger from the view model.
        serialQueue.async { [weak self] in
            self?.diagnosticSubject.send("OpenAI Cheap refresh requested: \(reason)")
            self?.flushUtteranceIfAny(force: true)
        }
    }

    // MARK: - On-device VAD
    //
    // Same energy-based VAD as the Groq pipeline. The thresholds and
    // length caps are shared via `Constants.API.groq…` rather than
    // duplicating, so any field-tuning we do for Groq automatically
    // benefits this provider too (and vice-versa).

    private func appendAndRunVAD(_ data: Data) {
        pcmBuffer.append(data)

        let rms = pcm16RMS(data)
        let sampleRate = Constants.API.openAITranscribeInputSampleRate
        let sampleCount = data.count / MemoryLayout<Int16>.size
        consumedSamples += sampleCount

        if rms >= Constants.API.groqVADSpeechRMSThreshold {
            sawSpeechThisUtterance = true
            trailingSilenceSamples = 0
        } else if rms < Constants.API.groqVADSilenceRMSThreshold {
            trailingSilenceSamples += sampleCount
        } else {
            trailingSilenceSamples = 0
        }

        let silenceSecondsAccumulated = Double(trailingSilenceSamples) / sampleRate
        if sawSpeechThisUtterance && silenceSecondsAccumulated >= Constants.API.groqVADSilenceSeconds {
            flushUtteranceIfAny(force: false)
            return
        }

        let utteranceSeconds = Double(consumedSamples) / sampleRate
        if utteranceSeconds >= Constants.API.groqMaxUtteranceSeconds {
            diagnosticSubject.send("OpenAI Cheap force-flushing utterance (max length \(Int(utteranceSeconds))s reached)")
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

    private func flushUtteranceIfAny(force: Bool) {
        let sampleRate = Constants.API.openAITranscribeInputSampleRate
        let utteranceSeconds = Double(consumedSamples) / sampleRate

        if !force && utteranceSeconds < Constants.API.groqMinUtteranceSeconds {
            resetUtteranceBuffer()
            return
        }
        if !sawSpeechThisUtterance {
            resetUtteranceBuffer()
            return
        }

        let pcmSnapshot = pcmBuffer
        resetUtteranceBuffer()

        guard let wav = makeWAV(pcm16Mono: pcmSnapshot, sampleRate: Int(sampleRate)) else {
            diagnosticSubject.send("OpenAI Cheap: WAV serialization failed (skip utterance)")
            droppedUtterances += 1
            return
        }
        sentUtterances += 1
        diagnosticSubject.send("OpenAI Cheap utterance \(sentUtterances) → transcribe (\(Int(utteranceSeconds * 1000))ms, \(wav.count / 1024)KB)")
        publishHealth(quality: .good, event: "OpenAI Cheap sent utterance \(sentUtterances)")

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
    // 44-byte RIFF/WAVE header followed by raw PCM data, PCM16 mono.
    // Reference: http://soundfile.sapp.org/doc/WaveFormat/
    //
    // (Kept self-contained instead of factoring out so that this service
    // file matches the same self-contained shape as GroqRealtimeService —
    // makes side-by-side review easy.)
    private func makeWAV(pcm16Mono pcm: Data, sampleRate: Int) -> Data? {
        let dataSize = UInt32(pcm.count)
        let totalSize = UInt32(36 + Int(dataSize))
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample) / 8
        let blockAlign: UInt16 = channels * bitsPerSample / 8

        var header = Data()
        header.append("RIFF".data(using: .ascii)!)
        header.appendLE(totalSize)
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        header.appendLE(UInt32(16))                  // PCM fmt chunk size
        header.appendLE(UInt16(1))                   // PCM format code
        header.appendLE(channels)
        header.appendLE(UInt32(sampleRate))
        header.appendLE(byteRate)
        header.appendLE(blockAlign)
        header.appendLE(bitsPerSample)
        header.append("data".data(using: .ascii)!)
        header.appendLE(dataSize)
        header.append(pcm)
        return header
    }

    // MARK: - Transcribe + chat pipeline

    private func transcribeAndTranslate(wavData: Data) {
        guard let apiKey = apiKey, !apiKey.isEmpty else {
            diagnosticSubject.send("OpenAI Cheap: missing API key on flush — skipping")
            return
        }
        let srcLang = sourceLanguageCode
        let targetLang = targetLanguageCode

        transcribe(wavData: wavData, apiKey: apiKey, sourceLang: srcLang) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let err):
                self.serialQueue.async {
                    self.diagnosticSubject.send("OpenAI Cheap STT error: \(err.localizedDescription)")

                    // Classify HTTP 401 / 403 as an auth failure so the
                    // UI surfaces the credential editor instead of a
                    // generic "translation failed" toast. Without this
                    // every utterance silently retried with the same
                    // bad key and produced one banner per chunk.
                    //
                    // We also extract the JSON `error.message` from the
                    // OpenAI body and surface it in the UI banner so the
                    // user sees the actual reason ("Incorrect API key
                    // provided", "You exceeded your current quota", etc.)
                    // instead of just "translation failed".
                    if case let OpenAITranscribeError.http(status, body) = err,
                       status == 401 || status == 403 {
                        let detail = Self.extractOpenAIErrorMessage(from: body)
                        self.emit(state: .invalidAPIKey)
                        self.emit(error: .apiKeyRejected(
                            provider: "OpenAI Cheap",
                            serverDetail: detail
                        ))
                    } else {
                        self.emit(error: .apiError("OpenAI STT failed: \(err.localizedDescription)"))
                    }
                }
            case .success(let recognizedText):
                guard !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.serialQueue.async {
                        self.diagnosticSubject.send("OpenAI Cheap STT: empty transcript, skipping translate")
                    }
                    return
                }

                // Hallucination guard — see Groq's notes; gpt-4o-mini-transcribe
                // shares Whisper's failure mode on near-silent audio.
                let normalizedRecognized = self.normalize(recognizedText)
                let nowRecognized = Date()
                let withinWindow = nowRecognized.timeIntervalSince(self.lastRecognizedAt) < self.recognizedDedupWindowSeconds
                if withinWindow && normalizedRecognized == self.lastRecognizedNormalized {
                    self.serialQueue.async {
                        self.diagnosticSubject.send("OpenAI Cheap STT: duplicate of previous turn (\(recognizedText.prefix(40))), skipping translate")
                    }
                    return
                }
                self.lastRecognizedNormalized = normalizedRecognized
                self.lastRecognizedAt = nowRecognized

                let detected = LanguageDetector.detect(recognizedText)
                self.serialQueue.async {
                    self.diagnosticSubject.send("OpenAI Cheap STT → text (\(recognizedText.count) chars)" + (detected.map { ", detected=\($0)" } ?? ""))
                    self.emit(inputTranscript: recognizedText, phase: .final)
                    if let detected = detected {
                        self.emit(detectedSourceLanguage: detected)
                    }
                }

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

                Task { [weak self] in
                    guard let self = self else { return }
                    await self.chatTranslateStreaming(
                        text: recognizedText,
                        apiKey: apiKey,
                        sourceLang: effectiveSrc,
                        targetLang: targetLang
                    )
                }
            }
        }
    }

    private enum OpenAITranscribeError: Error, LocalizedError {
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

    /// Pull the user-readable `error.message` out of an OpenAI error
    /// response body. OpenAI returns JSON of the shape:
    ///
    ///     {
    ///       "error": {
    ///         "message": "Incorrect API key provided: sk-…9A16.",
    ///         "type": "invalid_request_error",
    ///         "code": "invalid_api_key"
    ///       }
    ///     }
    ///
    /// On a truncated / malformed body we just return `nil` and let the
    /// caller fall back to a generic message. We also trim the
    /// "You can find your API key at https://…" suffix that OpenAI tacks
    /// on to most auth errors — it's noise inside our own settings UI
    /// where the user already has a "Manage key" affordance.
    fileprivate static func extractOpenAIErrorMessage(from body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errorObj = json["error"] as? [String: Any],
              let message = errorObj["message"] as? String,
              !message.isEmpty else {
            return nil
        }
        // Strip "You can find your API key at …" tail.
        if let range = message.range(of: " You can find your API key", options: .caseInsensitive) {
            return String(message[..<range.lowerBound])
        }
        return message
    }

    /// Multipart upload to `/v1/audio/transcriptions`. Returns the
    /// recognized text in the source language. Mirrors Groq's Whisper
    /// helper exactly — the endpoint shape is the same.
    private func transcribe(wavData: Data,
                            apiKey: String,
                            sourceLang: String,
                            completion: @escaping (Result<String, Error>) -> Void) {
        guard let url = URL(string: Constants.API.openAITranscribeBaseURL + Constants.API.openAITranscribeTranscriptionsPath) else {
            completion(.failure(OpenAITranscribeError.malformedRequest))
            return
        }
        let boundary = "----SpeechKeyOpenAI-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        // When the user picks "Auto-detect" as source, we OMIT the
        // `language` field entirely so the model does its own multilingual
        // detection. Sending the literal "auto" is rejected as an invalid
        // ISO-639-1 code.
        var fields: [String: String] = [
            "model": Constants.API.openAITranscribeSTTModel,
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
                completion(.failure(OpenAITranscribeError.decoding("no response")))
                return
            }
            if http.statusCode != 200 {
                let snippet = String(data: data, encoding: .utf8) ?? "(non-utf8)"
                diag.send("OpenAI Cheap STT HTTP \(http.statusCode) body=\(snippet.prefix(300))")
                completion(.failure(OpenAITranscribeError.http(http.statusCode, snippet)))
                return
            }
            // response_format=text means the body IS the transcript.
            let text = String(data: data, encoding: .utf8) ?? ""
            completion(.success(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        task.resume()
    }

    /// SSE-streaming chat completion against `gpt-4o-mini` for the
    /// translation step. Each token chunk is emitted to the delegate
    /// via `emit(outputTranscript:)` exactly the way OpenAI Realtime
    /// and Groq do, so the downstream LiveTranscript / sentence-flush /
    /// TTS pipeline works unchanged.
    @MainActor
    private func chatTranslateStreaming(
        text: String,
        apiKey: String,
        sourceLang: String,
        targetLang: String
    ) async {
        guard let url = URL(string: Constants.API.openAITranscribeBaseURL + Constants.API.openAITranscribeChatCompletionsPath) else {
            self.serialQueue.async {
                self.diagnosticSubject.send("OpenAI Cheap MT: malformed URL")
                self.emit(error: .apiError("OpenAI translation failed: bad URL"))
            }
            return
        }
        let targetName = TranslationLanguage.language(for: targetLang).name
        let sourceName = TranslationLanguage.language(for: sourceLang).name

        // Tight system prompt — keeps gpt-4o-mini from prefacing the
        // output with explanations ("Sure! Here is the translation: …")
        // or restating mid-thought audio cuts. Same lesson learned the
        // hard way for the Groq pipeline.
        //
        // Meeting Mode profile (Hybrid preset pivot): when the user
        // has the "Meeting Mode" preset selected, switch to a
        // Mandarin-business-tuned prompt that preserves technical
        // vocabulary verbatim (IGBT, MOSFET, BMS, ECU, ADAS, SiC,
        // GaN, OEM, KPI, etc.) and reads like natural English rather
        // than literal word-by-word translation. Same model, same
        // cost — only the prompt changes.
        let meeting = HybridModeSettings.meetingProfileEnabled
        let systemPrompt: String = {
            if meeting {
                return """
                You are a professional interpreter for Chinese↔English business meetings (automotive, power electronics, technical).
                Translate from \(sourceName) to \(targetName).
                Output ONLY the translation, no preamble, no quotes, no language tags.
                Preserve technical terminology VERBATIM (e.g. IGBT, MOSFET, BMS, ECU, TCU, ADAS, OBD, SiC, GaN, OEM, KPI, OKR, P&L, EBITDA).
                Keep the speaker's register — natural business English, not literal word-by-word.
                Do not repeat or restate. One translation per input.
                """
            }
            return "Translate from \(sourceName) to \(targetName). Output exactly one translation, nothing else. Do not repeat or restate the translation under any circumstances."
        }()

        let body: [String: Any] = [
            "model": Constants.API.openAITranscribeChatModel,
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
                self.diagnosticSubject.send("OpenAI Cheap MT: failed to serialize body")
                self.emit(error: .apiError("OpenAI translation failed: bad request"))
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
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                self.serialQueue.async {
                    self.diagnosticSubject.send("OpenAI Cheap MT stream: no HTTP response")
                    self.emit(error: .apiError("OpenAI MT stream: no response"))
                }
                return
            }
            if http.statusCode != 200 {
                var snippet = ""
                for try await line in bytes.lines {
                    snippet += line
                    if snippet.count > 300 { break }
                }
                self.serialQueue.async {
                    self.diagnosticSubject.send("OpenAI Cheap MT stream HTTP \(http.statusCode) body=\(snippet.prefix(300))")
                    if http.statusCode == 401 || http.statusCode == 403 {
                        // Auth error on the chat side — same key as STT,
                        // so this is the same root cause: bad / expired
                        // / unauthorized OpenAI key. Surface it as
                        // invalidAPIKey so the credential editor opens,
                        // and route the server-side detail message into
                        // the banner.
                        let detail = Self.extractOpenAIErrorMessage(from: snippet)
                        self.emit(state: .invalidAPIKey)
                        self.emit(error: .apiKeyRejected(
                            provider: "OpenAI Cheap",
                            serverDetail: detail
                        ))
                    } else {
                        self.emit(error: .apiError("OpenAI translation HTTP \(http.statusCode)"))
                    }
                }
                return
            }

            var accumulated = ""
            var firstTokenLogged = false
            let streamStartedAt = Date()

            for try await line in bytes.lines {
                guard !line.isEmpty else { continue }
                guard !line.hasPrefix(":") else { continue }
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let chunkData = payload.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: chunkData) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let firstChoice = choices.first else {
                    continue
                }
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
                        self.diagnosticSubject.send("OpenAI Cheap MT stream: first token in \(ttftMs) ms")
                    }
                }
                // Bypass `deliverTranslated`'s exact-match-within-window
                // dedup here — streaming token chunks are short and
                // frequently recur across utterances. Cross-utterance
                // dedup happens upstream in `TranscriptIngest`.
                self.serialQueue.async {
                    self.receivedTranscriptDeltas += 1
                    self.publishHealth(quality: .good, event: "OpenAI Cheap stream chunk")
                    self.emit(outputTranscript: content, phase: .delta)
                }
            }

            self.serialQueue.async {
                self.diagnosticSubject.send("OpenAI Cheap MT stream done (\(accumulated.count) chars total)")
            }
        } catch {
            self.serialQueue.async {
                self.diagnosticSubject.send("OpenAI Cheap MT stream error: \(error.localizedDescription)")
                self.emit(error: .apiError("OpenAI stream failed: \(error.localizedDescription)"))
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
        publishHealth(quality: .good, event: "OpenAI Cheap translated text")
        emit(outputTranscript: text, phase: .final)
    }

    private func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.trimmingCharacters(in: .punctuationCharacters)
        return stripped.lowercased()
    }

    /// Normalize an ISO/UN language code for source==target comparison
    /// without false negatives from "zh" vs "zh-CN" etc.
    private func normalizeLang(_ code: String) -> String {
        let lower = code.lowercased()
        if lower.hasPrefix("zh") { return "zh" }
        return String(lower.prefix(2))
    }

    // MARK: - Emit helpers (same shape as Groq / iFLYTEK / OpenAI Realtime)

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

// Little-endian append helper for the WAV header builder above. Suffixed
// `LE` (not `LittleEndian`) so it doesn't collide with the identical
// helper inside OpenAIRealtimeService.swift — Swift's overload resolution
// across separate fileprivate extensions on Data was inconsistent in
// release builds.
private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { self.append(contentsOf: $0) }
    }
}
