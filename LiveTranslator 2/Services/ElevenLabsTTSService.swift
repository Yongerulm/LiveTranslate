import Foundation

/// Thin HTTP client for ElevenLabs' Text-to-Speech API.
///
/// We deliberately request `output_format=pcm_24000` so the response
/// body is raw 24 kHz mono PCM16 — the SAME format OpenAI Realtime
/// streams. That lets `SpeechOutputService` route the bytes straight
/// into its existing `enqueueRealtimeAudio` playback path without an
/// extra MP3-decode step (which would add ~150 ms of latency and bring
/// in AVAudioFile/AVAudioCompressedBuffer plumbing).
///
/// Reference:
///   * Docs: https://elevenlabs.io/docs/api-reference/text-to-speech
///   * Auth: `xi-api-key: <YOUR_KEY>` header (NOT Bearer)
///   * Default model: `eleven_multilingual_v2` — covers all 30+ languages
///     the app currently translates into. Cheaper alternatives exist
///     (`eleven_turbo_v2_5`, `eleven_flash_v2_5`) but at lower quality;
///     we expose the model as a constant so it's easy to swap later if
///     pricing changes.
enum ElevenLabsTTSService {

    /// Default model ID. `eleven_multilingual_v2` is the sweet spot
    /// for translation use-cases: high quality + multilingual + stable
    /// pricing (~$0.30 per 1k characters at the lowest paid tier).
    ///
    /// `nonisolated` because the project default-isolates statics to
    /// the main actor under Swift 6 strict concurrency, but this is a
    /// plain string constant used as a default parameter value in an
    /// async function that can run from any executor. Without the
    /// attribute the compiler errors with "Main actor-isolated static
    /// property … can not be referenced from a non-isolated context."
    nonisolated static let defaultModelID = "eleven_multilingual_v2"

    /// REST endpoint base URL. Path is `/text-to-speech/{voice_id}`.
    nonisolated static let baseURL = "https://api.elevenlabs.io/v1/text-to-speech"

    /// Output sample rate of the PCM stream we ask the server for.
    /// 24 kHz matches OpenAI Realtime so both share the playback path.
    nonisolated static let outputSampleRate: Int = 24_000

    enum ServiceError: Error, LocalizedError {
        case missingAPIKey
        case missingVoiceID
        case malformedRequest
        case http(Int, String)
        case noData
        case network(Error)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:        return "ElevenLabs API key not configured"
            case .missingVoiceID:       return "ElevenLabs voice not selected"
            case .malformedRequest:     return "Failed to build ElevenLabs request"
            case .http(let code, _):    return "ElevenLabs HTTP \(code)"
            case .noData:               return "ElevenLabs returned no audio"
            case .network(let error):   return "ElevenLabs network error: \(error.localizedDescription)"
            }
        }
    }

    /// Synthesize `text` with the given voice. Returns raw PCM16 LE
    /// mono bytes at 24 kHz, ready to feed into
    /// `SpeechOutputService.enqueueRealtimeAudio`.
    ///
    /// HTTP failures are classified into `ServiceError` so callers can
    /// distinguish auth failures (HTTP 401) from quota exhaustion
    /// (HTTP 429) from transient network errors — useful for the
    /// fallback-to-iOS-voice behaviour in SpeechOutputService.
    nonisolated static func synthesize(
        text: String,
        voiceID: String,
        apiKey: String,
        modelID: String = defaultModelID,
        session: URLSession = .shared
    ) async throws -> Data {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw ServiceError.missingAPIKey }
        guard !voiceID.isEmpty else { throw ServiceError.missingVoiceID }

        guard let url = URL(string: "\(baseURL)/\(voiceID)?output_format=pcm_\(outputSampleRate)") else {
            throw ServiceError.malformedRequest
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(trimmedKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // `audio/pcm` Accept makes the server pick the raw PCM
        // negotiation if it ever drops the query-param convention.
        request.setValue("audio/pcm", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 12

        // Minimal body. `voice_settings` defaults on the server side
        // produce balanced output — we expose nothing for now, but the
        // place to tweak is here if users start asking for
        // "more expressive" / "more stable" knobs in Settings.
        let body: [String: Any] = [
            "text": text,
            "model_id": modelID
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
            return data
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.network(error)
        }
    }
}
