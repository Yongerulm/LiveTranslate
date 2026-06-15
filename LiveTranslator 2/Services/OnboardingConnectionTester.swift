import Foundation

/// Lightweight credential validator used during onboarding.
///
/// Goal: tell the user as quickly as possible whether the API key they
/// just pasted is recognised by the provider's auth endpoint, without
/// burning audio quota or running the full realtime handshake.
///
/// Each test is a single inexpensive HTTPS call — typically a `GET
/// /v1/models`-style endpoint that returns 200 on a valid key, 401 on
/// bad credentials, 429 on rate-limit. We translate those into a
/// three-state result the UI renders as 🟢 / 🟡 / 🔴.
///
/// What this is NOT:
///   * A full latency / quality benchmark (out of scope for onboarding).
///   * A guarantee that streaming + realtime audio will work (that
///     happens on the first session.connect inside the app — a 200 on
///     /models doesn't prove the realtime gateway is reachable from
///     the user's network).
///   * A test for providers that need bespoke auth flows. iFLYTEK
///     would require an HMAC-SHA256 signed WebSocket handshake to
///     verify — far too heavy for onboarding. We fall back to a
///     "credentials saved, will verify on first use" status there.
enum OnboardingConnectionTester {

    /// Three-state outcome surfaced to the onboarding UI.
    /// Matches the spec's 🟢 Connected / 🟡 Limited / 🔴 Failed.
    enum Status: Equatable {
        /// The provider acknowledged the key on a live endpoint.
        case connected(detail: String?)
        /// Credentials look syntactically valid + were saved, but no
        /// live check was performed (iFLYTEK) or the check came back
        /// with a soft-fail signal like 429 / quota-exceeded.
        case limited(reason: String)
        /// Hard rejection — 401, 403, or network unreachable.
        case failed(reason: String)
    }

    /// Run the test for `provider` using the supplied credentials.
    /// The credentials dictionary is shaped per provider:
    ///   * single-key providers (OpenAI, Groq, Anthropic, Qwen,
    ///     ElevenLabs, MiniMax) → `["apiKey": "<key>"]`. MiniMax
    ///     additionally accepts an optional `"groupID"`.
    ///   * iFLYTEK → `["appID": ..., "apiKey": ..., "apiSecret": ...]`
    ///
    /// `await`-able. Cancels cleanly if the caller's `Task` is cancelled.
    static func test(provider: RealtimeProviderID,
                     credentials: [String: String],
                     session: URLSession = .shared) async -> Status {
        switch provider {
        case .openAI, .openAITranscribe:
            return await pingOpenAI(apiKey: credentials["apiKey"], session: session)
        case .deepSeek:
            // DeepSeek isn't a primary provider in the onboarding
            // flow — it's a plugin configured directly in Settings
            // → iFLYTEK Backend. We accept the key as syntactically
            // valid and let the first real Hybrid MT call surface
            // any auth problem. Same treatment as iFLYTEK below.
            let key = credentials["apiKey"]?.trimmingCharacters(in: .whitespaces) ?? ""
            return key.isEmpty
                ? .failed(reason: "Missing DeepSeek API key.")
                : .limited(reason: "Key saved; first MT call will verify it.")
        case .groq:
            return await pingGroq(apiKey: credentials["apiKey"], session: session)
        case .qwen:
            return await pingQwen(apiKey: credentials["apiKey"], session: session)
        case .anthropic:
            return await pingAnthropic(apiKey: credentials["apiKey"], session: session)
        case .elevenLabs:
            return await pingElevenLabs(apiKey: credentials["apiKey"], session: session)
        case .miniMax:
            return await pingMiniMax(apiKey: credentials["apiKey"], groupID: credentials["groupID"], session: session)
        case .iflytek:
            // Verifying iFLYTEK requires HMAC-SHA256-signing a
            // WebSocket handshake which is heavier than the whole
            // rest of this file combined. We accept the credentials
            // and report "limited" — first real session will surface
            // any auth problem with a specific error message.
            return validateIFlytekFields(
                appID: credentials["appID"],
                apiKey: credentials["apiKey"],
                apiSecret: credentials["apiSecret"]
            )
        case .gemini:
            return .limited(reason: "Gemini setup needs Google Cloud configuration. Verify on first session.")
        }
    }

    // MARK: - Per-provider probes

    /// OpenAI Realtime + Cheap share the same key. We hit
    /// `GET /v1/models` (cheap, no token billing) and translate the
    /// HTTP code into our three states.
    private static func pingOpenAI(apiKey: String?, session: URLSession) async -> Status {
        guard let key = trimmedNonEmpty(apiKey) else {
            return .failed(reason: "API key is empty.")
        }
        guard let url = URL(string: "https://api.openai.com/v1/models") else {
            return .failed(reason: "Malformed test URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 8
        return await runHTTPProbe(request: request, session: session, providerLabel: "OpenAI")
    }

    private static func pingGroq(apiKey: String?, session: URLSession) async -> Status {
        guard let key = trimmedNonEmpty(apiKey) else {
            return .failed(reason: "API key is empty.")
        }
        guard let url = URL(string: "https://api.groq.com/openai/v1/models") else {
            return .failed(reason: "Malformed test URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 8
        return await runHTTPProbe(request: request, session: session, providerLabel: "Groq")
    }

    /// Alibaba DashScope international endpoint. Same OpenAI-style
    /// /models route — DashScope mirrors that schema.
    private static func pingQwen(apiKey: String?, session: URLSession) async -> Status {
        guard let key = trimmedNonEmpty(apiKey) else {
            return .failed(reason: "API key is empty.")
        }
        guard let url = URL(string: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/models") else {
            return .failed(reason: "Malformed test URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 8
        return await runHTTPProbe(request: request, session: session, providerLabel: "Qwen")
    }

    /// Anthropic uses `x-api-key` instead of Bearer. The
    /// `/v1/models` endpoint accepts a GET with the key header and
    /// returns the available Claude models.
    private static func pingAnthropic(apiKey: String?, session: URLSession) async -> Status {
        guard let key = trimmedNonEmpty(apiKey) else {
            return .failed(reason: "API key is empty.")
        }
        guard let url = URL(string: "https://api.anthropic.com/v1/models") else {
            return .failed(reason: "Malformed test URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 8
        return await runHTTPProbe(request: request, session: session, providerLabel: "Anthropic")
    }

    /// ElevenLabs auth header is `xi-api-key`. Voices endpoint is
    /// the cheapest valid GET.
    private static func pingElevenLabs(apiKey: String?, session: URLSession) async -> Status {
        guard let key = trimmedNonEmpty(apiKey) else {
            return .failed(reason: "API key is empty.")
        }
        guard let url = URL(string: "https://api.elevenlabs.io/v1/voices") else {
            return .failed(reason: "Malformed test URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 8
        return await runHTTPProbe(request: request, session: session, providerLabel: "ElevenLabs")
    }

    /// MiniMax: `GET /v1/get_voice` with Bearer auth (and optional
    /// GroupId query param) is a cheap "list system voices" call
    /// that exists specifically for credential probing.
    private static func pingMiniMax(apiKey: String?, groupID: String?, session: URLSession) async -> Status {
        guard let key = trimmedNonEmpty(apiKey) else {
            return .failed(reason: "API key is empty.")
        }
        // Base URL — same host MiniMax voice-engine uses elsewhere.
        var components = URLComponents(string: "https://api.minimax.io/v1/get_voice")
        if let group = trimmedNonEmpty(groupID) {
            components?.queryItems = [URLQueryItem(name: "GroupId", value: group)]
        }
        guard let url = components?.url else {
            return .failed(reason: "Malformed test URL.")
        }
        var request = URLRequest(url: url)
        // MiniMax's get_voice endpoint accepts POST with empty body.
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = "{\"voice_type\":\"system\"}".data(using: .utf8)
        request.timeoutInterval = 8
        return await runHTTPProbe(request: request, session: session, providerLabel: "MiniMax")
    }

    // MARK: - iFLYTEK field validation (no live check)

    private static func validateIFlytekFields(appID: String?,
                                              apiKey: String?,
                                              apiSecret: String?) -> Status {
        let app    = trimmedNonEmpty(appID)
        let key    = trimmedNonEmpty(apiKey)
        let secret = trimmedNonEmpty(apiSecret)
        guard let app, let key, let secret else {
            return .failed(reason: "AppID, APIKey, and APISecret must all be filled in.")
        }
        // The console emits 8-char AppIDs and 32-char hex APIKey /
        // APISecret values. We accept ±2 from the typical lengths
        // to allow for occasional schema changes.
        let appOK    = (6...12).contains(app.count)
        let keyOK    = (28...40).contains(key.count)
        let secretOK = (28...40).contains(secret.count)
        guard appOK && keyOK && secretOK else {
            return .failed(reason: "Credentials don't match the expected iFLYTEK format. Re-copy from the global console.")
        }
        return .limited(reason: "Credentials saved. iFLYTEK uses signed WebSocket handshake — live check happens on first translation.")
    }

    // MARK: - HTTP probe + helpers

    /// Run an arbitrary GET probe and classify the result. Centralises
    /// the 200/401/403/429 → Status mapping so we don't repeat it per
    /// provider.
    private static func runHTTPProbe(request: URLRequest,
                                     session: URLSession,
                                     providerLabel: String) async -> Status {
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed(reason: "\(providerLabel) returned an unexpected response.")
            }
            switch http.statusCode {
            case 200...299:
                return .connected(detail: "\(providerLabel) accepted the key.")
            case 401, 403:
                return .failed(reason: "\(providerLabel) rejected the key (HTTP \(http.statusCode)). Check that you copied the full key from the console.")
            case 429:
                return .limited(reason: "\(providerLabel) rate-limited the test call (HTTP 429). The key is likely valid — try again in a moment.")
            case 400:
                // Some providers (MiniMax) return 400 for unauthenticated
                // requests with a body schema error. Treat as "valid key
                // but our probe shape might be off" — saved + retry-on-use.
                return .limited(reason: "\(providerLabel) returned HTTP 400. Credentials saved; live check happens on first translation.")
            case 500...599:
                return .limited(reason: "\(providerLabel) had a server error (HTTP \(http.statusCode)). Try again shortly.")
            default:
                return .failed(reason: "\(providerLabel) responded with HTTP \(http.statusCode).")
            }
        } catch is CancellationError {
            return .failed(reason: "Test cancelled.")
        } catch let urlError as URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return .failed(reason: "No internet connection.")
            case .timedOut:
                return .limited(reason: "\(providerLabel) didn't respond in time. Credentials saved; retry from Settings if you keep seeing this.")
            case .cannotFindHost, .cannotConnectToHost:
                return .failed(reason: "Can't reach \(providerLabel) (DNS/host error).")
            default:
                return .failed(reason: "Network error: \(urlError.localizedDescription)")
            }
        } catch {
            return .failed(reason: "Unexpected error: \(error.localizedDescription)")
        }
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
