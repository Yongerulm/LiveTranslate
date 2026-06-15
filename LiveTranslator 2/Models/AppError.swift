import Foundation

enum AppError: LocalizedError {
    case microphonePermissionDenied
    case noInternet
    case apiError(String)
    case webSocketDisconnected
    case audioSetupFailed(String? = nil)
    /// "No key stored for this provider." — purely a missing-credential
    /// state, before any network attempt. Triggers the setup-sheet
    /// flow in the UI.
    case apiKeyMissing
    /// "Key stored, but the provider's server rejected it (HTTP 401 /
    /// 403)." Includes the provider's display name and an optional
    /// server-side detail message so the user sees EXACTLY why their
    /// key isn't being accepted (e.g. "Incorrect API key provided").
    /// Distinct from `.apiKeyMissing` because the fix is different:
    /// the user needs to rotate the key in their dashboard, not just
    /// enter one.
    case apiKeyRejected(provider: String, serverDetail: String?)

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone access is required. Please enable it in Settings."
        case .noInternet:
            return "No internet connection. Please check your network."
        case .apiError(let message):
            return "Translation error: \(message)"
        case .webSocketDisconnected:
            return "Connection to translation server lost. Retrying..."
        case .audioSetupFailed(let message):
            if let message, !message.isEmpty {
                return "Failed to initialize audio capture: \(message)"
            }
            return "Failed to initialize audio capture."
        case .apiKeyMissing:
            // Provider-neutral wording on purpose — the active provider
            // can be any of them, and the UI surfaces the provider name
            // in the setup sheet anyway. Old text "OpenAI API key is
            // not configured" was misleading when the user was on Qwen
            // or iFLYTEK.
            return "API key for the active provider is not configured."
        case .apiKeyRejected(let provider, let serverDetail):
            if let detail = serverDetail, !detail.isEmpty {
                return "\(provider) rejected the API key: \(detail). Check your key at the provider's dashboard."
            }
            return "\(provider) rejected the stored API key. Open Settings → AI Providers → \(provider) → API Key to replace it."
        }
    }
}
