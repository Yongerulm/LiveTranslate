import Foundation

/// Thin HTTP client for MiniMax's Text-to-Audio v2 endpoint.
///
/// Why this exists in addition to `ElevenLabsTTSService`:
///   * MiniMax is the China-market alternative — accessible from
///     Mainland networks without VPN, generous free quota, and
///     particularly strong on Mandarin / Cantonese / Asian languages.
///   * The audio format we request matches the rest of the app's
///     playback pipeline: raw 24 kHz mono PCM16 LE. That lets
///     `SpeechOutputService` route the bytes straight into its
///     existing `enqueueRealtimeAudio` playback path — the same path
///     OpenAI Realtime and ElevenLabs share — without an MP3-decode
///     hop.
///
/// API shape:
///   * Endpoint: `POST https://api.minimax.io/v1/t2a_v2?GroupId=<groupID>`
///   * Auth: `Authorization: Bearer <API_KEY>` header (NOT xi-api-key
///     like ElevenLabs)
///   * Request body: JSON with `model`, `text`, `voice_setting`,
///     `audio_setting`. We request `format: "pcm"` + `sample_rate: 24000`.
///   * Response: JSON envelope containing a hex-encoded `audio` blob
///     under `data.audio`. We decode the hex string and return the
///     PCM bytes ready to play.
///
/// References:
///   * Platform docs: https://platform.minimax.io/docs/api-reference/speech-t2a-http
///   * Voice catalog: 300+ system voices, naming convention
///     `Language_Trait_Type` (e.g. `English_Insightful_Speaker`)
///
/// MiniMax requires TWO credentials (API Key + GroupID) so the
/// configure path on the call-side is structurally different from
/// ElevenLabs (single key). KeychainHelper handles persistence; this
/// service only takes the values as parameters.
enum MiniMaxTTSService {

    /// Default model. `speech-2.6-turbo` is the latest turbo
    /// generation — comparable quality to `speech-02-turbo` (the
    /// previous default) with noticeably faster first-token latency
    /// from MiniMax's inference stack. The `*-hd` siblings are
    /// higher fidelity but ~2× slower, so we save them for an
    /// optional "HD mode" toggle later. The model is exposed as a
    /// default parameter so callers can override per-call.
    nonisolated static let defaultModelID = "speech-2.6-turbo"

    /// REST endpoint base URL. We use the international endpoint by
    /// default; the China endpoint (`api.minimaxi.chat`) exists too
    /// and could be added later as a region toggle if users in
    /// Mainland China report latency issues.
    nonisolated static let baseURL = "https://api.minimax.io/v1/t2a_v2"

    /// Output sample rate of the PCM stream we ask the server for.
    /// 24 kHz matches OpenAI Realtime + ElevenLabs so all three share
    /// the playback path.
    nonisolated static let outputSampleRate: Int = 24_000

    enum ServiceError: Error, LocalizedError {
        case missingAPIKey
        case missingVoiceID
        case malformedRequest
        case http(Int, String)
        /// MiniMax wraps the audio in a JSON envelope with its own
        /// `base_resp.status_code` independent of the HTTP status.
        /// A 200 OK can still carry an API-level error (e.g. quota
        /// exhausted, invalid voice ID). We surface that explicitly
        /// so the diagnostic layer can show the real reason.
        case apiError(Int, String)
        case noData
        case decoding(String)
        case network(Error)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:        return "MiniMax API key not configured"
            case .missingVoiceID:       return "MiniMax voice not selected"
            case .malformedRequest:     return "Failed to build MiniMax request"
            case .http(let code, _):    return "MiniMax HTTP \(code)"
            case .apiError(let code, let msg): return "MiniMax API error \(code): \(msg)"
            case .noData:               return "MiniMax returned no audio"
            case .decoding(let msg):    return "MiniMax response decoding failed: \(msg)"
            case .network(let error):   return "MiniMax network error: \(error.localizedDescription)"
            }
        }
    }

    /// Synthesize `text` with the given voice. Returns raw PCM16 LE
    /// mono bytes at 24 kHz, ready to feed into
    /// `SpeechOutputService.enqueueRealtimeAudio`.
    ///
    /// `groupID` is optional. The MiniMax platform historically
    /// required the Group ID as a query parameter for billing
    /// attribution, but newer accounts (post-2026 redesign) derive
    /// it server-side from the API key and the field has disappeared
    /// from the dashboard. We forward the Group ID as a query param
    /// when the caller has one cached; otherwise we hit the bare
    /// endpoint and let the server resolve attribution itself.
    nonisolated static func synthesize(
        text: String,
        voiceID: String,
        apiKey: String,
        groupID: String? = nil,
        modelID: String = defaultModelID,
        session: URLSession = .shared
    ) async throws -> Data {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedGroup = groupID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedKey.isEmpty else { throw ServiceError.missingAPIKey }
        guard !voiceID.isEmpty else { throw ServiceError.missingVoiceID }

        // Only attach the GroupId query param when we actually have
        // a value — older accounts paste it in here, newer accounts
        // leave the field blank and the server derives it from the
        // API key. `URLComponents` with a nil `queryItems` produces
        // a clean bare URL (no trailing `?`).
        var components = URLComponents(string: baseURL)
        if !trimmedGroup.isEmpty {
            components?.queryItems = [URLQueryItem(name: "GroupId", value: trimmedGroup)]
        }
        guard let url = components?.url else {
            throw ServiceError.malformedRequest
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 12

        // Request body. Notable choices:
        //   * `stream: false` — the streaming variant uses a different
        //     SSE encoding; the simple non-streaming response keeps
        //     the parser tiny. First-audio latency is fine for our
        //     sentence-by-sentence cadence (we already buffer to
        //     sentence boundaries on the client side).
        //   * `audio_setting.format = "pcm"` + `sample_rate = 24000`
        //     — matches OpenAI Realtime + ElevenLabs so all three
        //     share the same playback path.
        //   * `voice_setting.speed = 1.0` — neutral default; future
        //     UI knob could expose this.
        let body: [String: Any] = [
            "model": modelID,
            "text": text,
            "stream": false,
            "voice_setting": [
                "voice_id": voiceID,
                "speed": 1.0,
                "vol": 1.0,
                "pitch": 0
            ],
            "audio_setting": [
                "sample_rate": outputSampleRate,
                "bitrate": 128_000,
                "format": "pcm",
                "channel": 1
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            throw ServiceError.malformedRequest
        }
        request.httpBody = bodyData

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw ServiceError.noData
            }
            if http.statusCode != 200 {
                let snippet = String(data: data, encoding: .utf8) ?? "(non-utf8 body)"
                throw ServiceError.http(http.statusCode, snippet)
            }
            guard !data.isEmpty else { throw ServiceError.noData }

            // Parse the JSON envelope. Shape:
            //   {
            //     "data": { "audio": "<hex string>", "status": 2, ... },
            //     "base_resp": { "status_code": 0, "status_msg": "success" }
            //   }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ServiceError.decoding("response body is not a JSON object")
            }

            // Check the API-level error first — a 200 OK can still
            // carry an API failure (quota, invalid voice, etc).
            if let baseResp = json["base_resp"] as? [String: Any] {
                let statusCode = (baseResp["status_code"] as? Int) ?? -1
                let statusMsg  = (baseResp["status_msg"]  as? String) ?? "(no status_msg)"
                if statusCode != 0 {
                    throw ServiceError.apiError(statusCode, statusMsg)
                }
            }

            guard let dataField = json["data"] as? [String: Any],
                  let hexAudio  = dataField["audio"] as? String,
                  !hexAudio.isEmpty else {
                throw ServiceError.decoding("missing data.audio in response")
            }

            guard let pcm = decodeHexString(hexAudio) else {
                throw ServiceError.decoding("hex audio payload couldn't be decoded")
            }
            guard !pcm.isEmpty else { throw ServiceError.noData }
            return pcm
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.network(error)
        }
    }

    /// Streaming variant of `synthesize`. Returns an
    /// `AsyncThrowingStream<Data, Error>` that yields PCM chunks as
    /// they arrive from the MiniMax SSE response — the caller can
    /// feed each chunk to the playback engine immediately, so audio
    /// starts within ~200-400 ms of the POST instead of waiting for
    /// the entire synth to complete (~500-1500 ms for short text on
    /// `speech-2.6-turbo`).
    ///
    /// SSE response shape (one `data:` line per audio chunk):
    /// ```
    ///   data: { "data": { "audio": "<hex>", "status": 1 }, "base_resp": { "status_code": 0 } }
    ///   data: { "data": { "audio": "<hex>", "status": 1 }, ... }
    ///   data: { "data": { "audio": "",      "status": 2 }, ... }   ← final marker
    /// ```
    ///
    /// We pass `stream_options.exclude_aggregated_audio: true` so the
    /// final chunk doesn't redundantly re-send the entire audio (the
    /// non-streaming summary block) — we already played every byte.
    ///
    /// The stream completes when the server sends `status: 2`, when
    /// the HTTP body ends, or when the caller's iterator goes out of
    /// scope (which cancels the underlying `URLSession.bytes` task).
    /// API-level errors (auth, quota, voice-not-found) are thrown
    /// from inside the iterator.
    nonisolated static func synthesizeStreaming(
        text: String,
        voiceID: String,
        apiKey: String,
        groupID: String? = nil,
        modelID: String = defaultModelID,
        session: URLSession = .shared
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedGroup = groupID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !trimmedKey.isEmpty else {
                        continuation.finish(throwing: ServiceError.missingAPIKey)
                        return
                    }
                    guard !voiceID.isEmpty else {
                        continuation.finish(throwing: ServiceError.missingVoiceID)
                        return
                    }

                    var components = URLComponents(string: baseURL)
                    if !trimmedGroup.isEmpty {
                        components?.queryItems = [URLQueryItem(name: "GroupId", value: trimmedGroup)]
                    }
                    guard let url = components?.url else {
                        continuation.finish(throwing: ServiceError.malformedRequest)
                        return
                    }

                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    request.timeoutInterval = 12

                    // `stream: true` + `exclude_aggregated_audio: true`
                    // is the canonical "give me audio chunks as you
                    // generate them, don't append a full-payload
                    // summary at the end" configuration. See the
                    // William Chong Feb-2026 SDK post for context.
                    let body: [String: Any] = [
                        "model": modelID,
                        "text": text,
                        "stream": true,
                        "stream_options": [
                            "exclude_aggregated_audio": true
                        ],
                        "voice_setting": [
                            "voice_id": voiceID,
                            "speed": 1.0,
                            "vol": 1.0,
                            "pitch": 0
                        ],
                        "audio_setting": [
                            "sample_rate": outputSampleRate,
                            "bitrate": 128_000,
                            "format": "pcm",
                            "channel": 1
                        ]
                    ]
                    guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
                        continuation.finish(throwing: ServiceError.malformedRequest)
                        return
                    }
                    request.httpBody = bodyData

                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        continuation.finish(throwing: ServiceError.noData)
                        return
                    }
                    if http.statusCode != 200 {
                        // Drain a small head of the body for the
                        // error message. SSE error responses are
                        // typically a single non-SSE JSON object.
                        var snippet = ""
                        for try await line in bytes.lines {
                            snippet += line
                            if snippet.count > 300 { break }
                        }
                        continuation.finish(throwing: ServiceError.http(http.statusCode, snippet))
                        return
                    }

                    // Iterate line-by-line. Each meaningful SSE line
                    // begins with `data:`; we strip the prefix, parse
                    // the JSON envelope, and yield decoded PCM. Other
                    // line types (comments starting with `:`, the
                    // empty separators between events) are skipped.
                    for try await line in bytes.lines {
                        if Task.isCancelled {
                            continuation.finish()
                            return
                        }
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        // MiniMax doesn't use the `[DONE]` sentinel,
                        // but tolerate it in case future versions add
                        // one (matches the OpenAI/Groq SSE
                        // convention).
                        if payload == "[DONE]" { break }
                        guard let chunkData = payload.data(using: .utf8),
                              let json = try? JSONSerialization.jsonObject(with: chunkData) as? [String: Any] else {
                            continue
                        }

                        if let baseResp = json["base_resp"] as? [String: Any] {
                            let statusCode = (baseResp["status_code"] as? Int) ?? -1
                            let statusMsg  = (baseResp["status_msg"]  as? String) ?? "(no status_msg)"
                            if statusCode != 0 {
                                continuation.finish(throwing: ServiceError.apiError(statusCode, statusMsg))
                                return
                            }
                        }

                        guard let dataField = json["data"] as? [String: Any] else { continue }

                        // `status: 2` = final marker (with empty
                        // audio because of exclude_aggregated_audio).
                        // Any non-empty audio in a non-final chunk
                        // gets decoded and yielded.
                        if let hexAudio = dataField["audio"] as? String,
                           !hexAudio.isEmpty,
                           let pcm = decodeHexString(hexAudio),
                           !pcm.isEmpty {
                            continuation.yield(pcm)
                        }

                        if let status = dataField["status"] as? Int, status == 2 {
                            break
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let error as ServiceError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: ServiceError.network(error))
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Decode a hex-encoded string ("a1b2c3...") into raw bytes.
    /// MiniMax returns the PCM payload as a lowercase hex string —
    /// not base64 — so we have a small decoder here rather than pull
    /// in a dependency. Returns nil for odd-length strings or any
    /// non-hex character.
    ///
    /// `nonisolated` because under Swift 6 strict concurrency the
    /// enum's statics default-isolate to the main actor, but
    /// `synthesize` is `nonisolated` and runs on a URLSession
    /// completion executor — calling a main-actor-isolated helper
    /// from there is an error. Same pattern as `defaultModelID` /
    /// `baseURL` constants above.
    nonisolated private static func decodeHexString(_ hex: String) -> Data? {
        // Lowercase + strip whitespace defensively; the server output
        // is already lowercase but be tolerant of pretty-printed
        // copies if anyone ever pastes one into a test.
        let trimmed = hex.replacingOccurrences(of: " ", with: "")
                         .replacingOccurrences(of: "\n", with: "")
        guard trimmed.count % 2 == 0 else { return nil }

        var bytes = [UInt8]()
        bytes.reserveCapacity(trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(index, offsetBy: 2)
            guard let byte = UInt8(trimmed[index..<next], radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }
}
