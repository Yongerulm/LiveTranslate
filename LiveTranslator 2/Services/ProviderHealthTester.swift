import Foundation

/// Section 3 (Phase 3) — Layer-by-layer health test for a provider.
///
/// `OnboardingConnectionTester` answers the question "is the key
/// valid?". This service goes one level deeper: it tests each layer
/// of the actual translation pipeline (Key, STT, MT, TTS) separately
/// so the user can see exactly which one is failing.
///
/// Typical UX:
///   * User pastes key, app reports it works.
///   * Three weeks later translation suddenly fails.
///   * User opens Provider Health → taps Run Test.
///   * Report: ✅ Key, ❌ STT (insufficient_quota), ✅ MT, ✅ TTS.
///   * User understands: STT model has separate quota; top up that
///     budget rather than blaming the whole provider.
///
/// All tests are deliberately tiny — STT uploads ~1 second of silent
/// PCM, MT translates a single short word. We're testing access, not
/// quality. Cost per Run is fractions of a cent across all layers.
enum ProviderHealthTester {

    // MARK: - Public types

    /// Per-layer status. Mirrors `OnboardingConnectionTester.Status`
    /// but split per layer.
    enum LayerStatus: Equatable {
        case ok(detail: String? = nil)
        case warning(reason: String)
        case failed(reason: String, category: FriendlyError.Category)
        case notApplicable
        case pending      // initial state before user taps Run
    }

    /// Composite result returned to the UI.
    struct Report: Equatable {
        let provider: RealtimeProviderID
        let key: LayerStatus
        let stt: LayerStatus
        let mt: LayerStatus
        let tts: LayerStatus
        let network: LayerStatus
        let lastTestedAt: Date

        /// Overall traffic-light derived from the worst layer. Maps
        /// to the spec's green / yellow / red bands.
        var overall: Overall {
            let layers = [key, stt, mt, tts, network]
            if layers.contains(where: \.isFailure) { return .red }
            if layers.contains(where: \.isWarning) { return .yellow }
            if layers.allSatisfy(\.isOkOrNA) { return .green }
            return .yellow
        }

        enum Overall {
            case green, yellow, red
        }
    }

    // MARK: - Public API

    /// Run the full health test for `provider` using `credentials`.
    /// Layer tests run sequentially so the user can watch them tick
    /// (the UI can subscribe to incremental progress via the
    /// `progress` callback).
    static func runHealthCheck(
        provider: RealtimeProviderID,
        credentials: [String: String],
        session: URLSession = .shared,
        progress: ((Report) -> Void)? = nil
    ) async -> Report {
        var report = Report(
            provider: provider,
            key: .pending,
            stt: .pending,
            mt: .pending,
            tts: .pending,
            network: .pending,
            lastTestedAt: Date()
        )
        progress?(report)

        // Step 1 — Key validation. Reuses the existing onboarding
        // tester so the two stay in sync.
        let keyStatus = await testKey(provider: provider, credentials: credentials, session: session)
        report = report.with(key: keyStatus)
        progress?(report)

        // If the key itself is rejected, downstream layer tests
        // would all fail with auth errors — skip them rather than
        // mis-attributing the auth failure to STT/MT/TTS.
        if case .failed = keyStatus {
            report = report.with(
                stt: .notApplicable,
                mt: .notApplicable,
                tts: .notApplicable,
                network: .ok(detail: "Reached provider; key was rejected.")
            )
            progress?(report)
            return report
        }

        // Step 2 — STT (only meaningful for text-pipeline providers).
        let sttStatus = await testSTT(provider: provider, credentials: credentials, session: session)
        report = report.with(stt: sttStatus)
        progress?(report)

        // Step 3 — MT (chat-completion access).
        let mtStatus = await testMT(provider: provider, credentials: credentials, session: session)
        report = report.with(mt: mtStatus)
        progress?(report)

        // Step 4 — TTS. iOS providers don't ship their own TTS so we
        // report N/A unless ElevenLabs / MiniMax credentials are
        // present alongside the active provider.
        let ttsStatus = testTTSApplicability(provider: provider)
        report = report.with(tts: ttsStatus)
        progress?(report)

        // Step 5 — Network reachability. Implicit ok if any of the
        // above succeeded; explicit warning if all upstream tests
        // failed with network-class errors.
        let networkStatus = inferNetworkStatus(report: report)
        report = report.with(network: networkStatus)
        progress?(report)

        return report
    }

    // MARK: - Layer tests

    /// Key validation — delegates to `OnboardingConnectionTester` so
    /// the same probe shape is used in onboarding and health checks.
    private static func testKey(
        provider: RealtimeProviderID,
        credentials: [String: String],
        session: URLSession
    ) async -> LayerStatus {
        let result = await OnboardingConnectionTester.test(
            provider: provider,
            credentials: credentials,
            session: session
        )
        switch result {
        case .connected(let detail):
            return .ok(detail: detail)
        case .limited(let reason):
            return .warning(reason: reason)
        case .failed(let reason):
            // Classify the failure category so the UI can route the
            // user to the right action (top-up vs. switch key vs.
            // switch provider). We use the standard translator and
            // pull just the category out.
            let category = ErrorTranslator.translate(reason, providerLabel: provider.displayName).category
            return .failed(reason: reason, category: category)
        }
    }

    /// STT test — POST a tiny silent WAV to the transcription
    /// endpoint. We're checking access, not transcription quality.
    /// Only applies to text-pipeline providers; everything else
    /// returns `.notApplicable`.
    private static func testSTT(
        provider: RealtimeProviderID,
        credentials: [String: String],
        session: URLSession
    ) async -> LayerStatus {
        guard let key = credentials["apiKey"]?.trimmedNonEmpty else {
            return .notApplicable
        }
        switch provider {
        case .openAITranscribe:
            return await probeOpenAITranscribeSTT(apiKey: key, session: session)
        case .groq:
            return await probeGroqSTT(apiKey: key, session: session)
        case .openAI, .qwen, .iflytek, .gemini, .miniMax, .anthropic, .elevenLabs, .deepSeek:
            // Realtime / native-audio providers don't expose a
            // standalone STT endpoint — STT happens server-side
            // inside the realtime socket. DeepSeek is text-only
            // (MT engine, no STT). Same N/A treatment.
            return .notApplicable
        }
    }

    /// MT test — single chat-completion with a trivial prompt.
    /// Only applies where the pipeline has a separate MT call.
    private static func testMT(
        provider: RealtimeProviderID,
        credentials: [String: String],
        session: URLSession
    ) async -> LayerStatus {
        guard let key = credentials["apiKey"]?.trimmedNonEmpty else {
            return .notApplicable
        }
        switch provider {
        case .openAITranscribe:
            return await probeOpenAIChat(apiKey: key, session: session)
        case .groq:
            return await probeGroqChat(apiKey: key, session: session)
        case .openAI, .qwen, .iflytek, .gemini, .miniMax, .anthropic, .elevenLabs, .deepSeek:
            // Realtime providers do MT server-side as part of the
            // socket. DeepSeek IS an MT engine but it's only used
            // as a plugin inside the iFLYTEK Hybrid pipeline, not
            // tested standalone — its key validity is covered by
            // the Key test. Same N/A treatment.
            return .notApplicable
        }
    }

    private static func testTTSApplicability(provider: RealtimeProviderID) -> LayerStatus {
        // The TTS layer is either:
        //   * AVSpeechSynthesizer (always available) — we don't
        //     probe iOS itself, that's overkill.
        //   * Provider-native (OpenAI Realtime, Qwen, Gemini) — same
        //     socket as the realtime translation, no separate probe.
        //   * ElevenLabs / MiniMax — separate keys, would need
        //     dedicated probes. Out of scope for v1; report N/A.
        switch provider {
        case .openAI, .qwen, .gemini:
            return .ok(detail: "Provider streams native TTS over the realtime socket.")
        case .openAITranscribe, .groq, .iflytek, .anthropic:
            return .ok(detail: "Uses iOS on-device voice (AVSpeechSynthesizer).")
        case .elevenLabs, .miniMax, .deepSeek:
            // DeepSeek is text-only (no TTS); same N/A treatment
            // as the voice-engine plugins.
            return .notApplicable
        }
    }

    private static func inferNetworkStatus(report: Report) -> LayerStatus {
        let upstream = [report.key, report.stt, report.mt]
        let hasAnySuccess = upstream.contains(where: \.isOk)
        let allFailedNetwork = upstream.allSatisfy { status in
            if case let .failed(_, category) = status,
               category == .networkFailure {
                return true
            }
            return false
        }
        if hasAnySuccess {
            return .ok(detail: "Provider endpoint reachable.")
        }
        if allFailedNetwork {
            return .failed(reason: "Could not reach the provider on any endpoint.", category: .networkFailure)
        }
        return .ok(detail: "Provider endpoint reachable (auth-layer failures only).")
    }

    // MARK: - Provider-specific probes

    /// Probe `gpt-4o-mini-transcribe` by uploading a 0.1s silent
    /// PCM16 WAV. Any successful 200 means the model is accessible;
    /// 401/403/404/429 are classified per ErrorTranslator.
    private static func probeOpenAITranscribeSTT(apiKey: String, session: URLSession) async -> LayerStatus {
        let url = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 12
        request.httpBody = buildSilentWAVMultipart(
            boundary: boundary,
            model: Constants.API.openAITranscribeSTTModel
        )
        return await classifyHTTPResponse(request: request, session: session, layer: "STT")
    }

    private static func probeGroqSTT(apiKey: String, session: URLSession) async -> LayerStatus {
        let url = URL(string: "\(Constants.API.groqBaseURL)\(Constants.API.groqTranscriptionsPath)")!
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 12
        request.httpBody = buildSilentWAVMultipart(
            boundary: boundary,
            model: "whisper-large-v3-turbo"
        )
        return await classifyHTTPResponse(request: request, session: session, layer: "STT")
    }

    private static func probeOpenAIChat(apiKey: String, session: URLSession) async -> LayerStatus {
        let url = URL(string: "https://api.openai.com/v1/chat/completions")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        let body: [String: Any] = [
            "model": Constants.API.openAITranscribeChatModel,
            "messages": [["role": "user", "content": "Reply with the single word OK."]],
            "max_tokens": 4
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return await classifyHTTPResponse(request: request, session: session, layer: "MT")
    }

    private static func probeGroqChat(apiKey: String, session: URLSession) async -> LayerStatus {
        let url = URL(string: "\(Constants.API.groqBaseURL)\(Constants.API.groqChatCompletionsPath)")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        let body: [String: Any] = [
            "model": "llama-3.3-70b-versatile",
            "messages": [["role": "user", "content": "Reply with the single word OK."]],
            "max_tokens": 4
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return await classifyHTTPResponse(request: request, session: session, layer: "MT")
    }

    /// Map HTTP responses (and URLError network failures) into our
    /// layer status. Reads the response body when present so we can
    /// extract the OpenAI `error.type` field — that's the difference
    /// between `insufficient_quota` and `rate_limit_exceeded`.
    private static func classifyHTTPResponse(
        request: URLRequest,
        session: URLSession,
        layer: String
    ) async -> LayerStatus {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed(reason: "Unexpected response shape.", category: .unknown)
            }
            switch http.statusCode {
            case 200...299:
                return .ok(detail: "\(layer) endpoint responded OK.")
            case 401, 403:
                return .failed(reason: "Authentication rejected (HTTP \(http.statusCode)).",
                               category: .invalidAPIKey)
            case 429:
                // Distinguish insufficient_quota from rate_limit_exceeded
                // by parsing the response body. Mirrors the
                // ErrorTranslator policy.
                if let type = parseOpenAIErrorType(data: data) {
                    if type == "insufficient_quota" {
                        return .failed(reason: "Insufficient quota — top up project credit.",
                                       category: .insufficientQuota)
                    }
                    if type == "rate_limit_exceeded" {
                        return .warning(reason: "Rate limited (HTTP 429). Retry shortly.")
                    }
                }
                return .warning(reason: "HTTP 429 — rate or quota limit.")
            case 404:
                return .failed(reason: "Model not available on this key (HTTP 404). Check project tier.",
                               category: .modelNotAvailable)
            case 500...599:
                return .warning(reason: "Server error HTTP \(http.statusCode). Retry shortly.")
            default:
                return .failed(reason: "Unexpected HTTP \(http.statusCode).",
                               category: .unknown)
            }
        } catch let urlError as URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return .failed(reason: "No internet connection.", category: .networkFailure)
            case .timedOut:
                return .warning(reason: "\(layer) didn't respond in time.")
            case .cannotFindHost, .cannotConnectToHost:
                return .failed(reason: "Can't reach \(layer) host.", category: .networkFailure)
            default:
                return .failed(reason: urlError.localizedDescription, category: .networkFailure)
            }
        } catch {
            return .failed(reason: error.localizedDescription, category: .unknown)
        }
    }

    /// Extract `error.type` from an OpenAI-format error body so we
    /// can tell `insufficient_quota` apart from `rate_limit_exceeded`
    /// even though both arrive as HTTP 429.
    private static func parseOpenAIErrorType(data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let type = error["type"] as? String else {
            return nil
        }
        return type
    }

    /// Build a multipart/form-data body containing a 0.1-second
    /// silent PCM16 WAV (~3.2 kB). The endpoint accepts the upload
    /// as a valid transcription request, returns 200 with an empty
    /// transcript, and costs essentially nothing.
    private static func buildSilentWAVMultipart(boundary: String, model: String) -> Data {
        var body = Data()
        func append(_ s: String) { body.append(s.data(using: .utf8) ?? Data()) }

        // Model field
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        append("\(model)\r\n")

        // File field — silent 0.1s 16 kHz PCM16 mono WAV
        let wav = silentWAV(sampleRate: 16_000, durationSeconds: 0.1)
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"silence.wav\"\r\n")
        append("Content-Type: audio/wav\r\n\r\n")
        body.append(wav)
        append("\r\n--\(boundary)--\r\n")
        return body
    }

    /// Generate a tiny silent WAV — PCM16 mono. Just enough header
    /// + data for the transcription endpoint to accept it as valid.
    private static func silentWAV(sampleRate: Int, durationSeconds: Double) -> Data {
        let numSamples = Int(Double(sampleRate) * durationSeconds)
        let bytesPerSample = 2
        let dataSize = numSamples * bytesPerSample
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append("RIFF".data(using: .ascii)!)
        u32(UInt32(36 + dataSize))
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        u32(16)                                  // fmt chunk size
        u16(1)                                   // PCM
        u16(1)                                   // mono
        u32(UInt32(sampleRate))                  // sample rate
        u32(UInt32(sampleRate * bytesPerSample)) // byte rate
        u16(UInt16(bytesPerSample))              // block align
        u16(16)                                  // bits per sample
        data.append("data".data(using: .ascii)!)
        u32(UInt32(dataSize))
        data.append(Data(count: dataSize))       // silence
        return data
    }
}

// MARK: - LayerStatus helpers

extension ProviderHealthTester.LayerStatus {
    var isOk: Bool {
        if case .ok = self { return true }
        return false
    }
    var isOkOrNA: Bool {
        switch self {
        case .ok, .notApplicable: return true
        default: return false
        }
    }
    var isWarning: Bool {
        if case .warning = self { return true }
        return false
    }
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - String trim helper (local to this file)

private extension String {
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Report mutation helpers

private extension ProviderHealthTester.Report {
    func with(
        key: ProviderHealthTester.LayerStatus? = nil,
        stt: ProviderHealthTester.LayerStatus? = nil,
        mt: ProviderHealthTester.LayerStatus? = nil,
        tts: ProviderHealthTester.LayerStatus? = nil,
        network: ProviderHealthTester.LayerStatus? = nil
    ) -> ProviderHealthTester.Report {
        ProviderHealthTester.Report(
            provider: self.provider,
            key:     key     ?? self.key,
            stt:     stt     ?? self.stt,
            mt:      mt      ?? self.mt,
            tts:     tts     ?? self.tts,
            network: network ?? self.network,
            lastTestedAt: Date()
        )
    }
}
