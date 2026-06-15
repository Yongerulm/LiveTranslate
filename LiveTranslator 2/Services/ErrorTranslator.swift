import Foundation

/// Centralises the "raw provider error → human-readable message"
/// translation called for by Stabilization Phase 2, Section 4.
///
/// Every error surface in SpeechKey (banner, sheet, settings page,
/// onboarding) reads from `FriendlyError` instead of building a
/// string out of whatever the provider threw. This keeps the user
/// out of HTTP-code land and gives us a single place to refine the
/// copy when we learn what trips up actual users.
///
/// Each translated error answers three questions:
///   * **What happened?** — one-line headline.
///   * **Why?** — short cause explanation.
///   * **What can the user do?** — actionable next step.
///
/// New raw-error patterns just need a `matches(...)` case in the
/// classifier below. The view layer never changes.
struct FriendlyError: Equatable {
    enum Category: String, Equatable {
        case invalidAPIKey
        case insufficientQuota   // Section 2: distinct from rateLimit
        case missingCredits
        case billingRequired
        case modelNotAvailable
        case realtimeNotAvailable
        case rateLimit
        case providerUnavailable // Section 2: 5xx / "the service is down"
        case networkFailure
        case vpnIssue
        case timeout
        case unknown
    }

    let category: Category
    /// One-line headline shown bold in the banner / sheet.
    let title: String
    /// 1-2 sentence cause explanation.
    let cause: String
    /// Actionable next step ("Open Settings → AI Providers → tap
    /// OpenAI to update your key").
    let action: String

    /// Section 6 — whether the realtime layer should auto-retry
    /// this error. Non-recoverable errors (invalid key, no quota,
    /// billing required, model unavailable) MUST stop reconnect
    /// loops; otherwise the app burns CPU and the user's API key
    /// gets rate-limited from rejection-flood.
    ///
    /// Recoverable errors (transient timeouts, socket closures,
    /// brief 5xx) keep their existing exponential-backoff
    /// reconnect path.
    var isRecoverable: Bool {
        switch category {
        case .invalidAPIKey,
             .insufficientQuota,
             .missingCredits,
             .billingRequired,
             .modelNotAvailable,
             .realtimeNotAvailable:
            return false
        case .rateLimit,
             .providerUnavailable,
             .networkFailure,
             .vpnIssue,
             .timeout,
             .unknown:
            return true
        }
    }

    /// Combined view-model-facing string. Use this for legacy code
    /// paths (`errorMessage`) that still expect a single String.
    /// Multiline so the host view can render it with a newline-aware
    /// `Text`.
    var combinedMessage: String {
        "\(title)\n\n\(cause)\n\n→ \(action)"
    }
}

enum ErrorTranslator {

    /// Translate any underlying error / HTTP code / raw provider
    /// string into a user-facing FriendlyError. Falls back to
    /// `.unknown` so callers always get a valid object — never
    /// surface a nil or the original stack trace.
    static func translate(_ raw: Error, providerLabel: String? = nil) -> FriendlyError {
        // Bridge through NSError to inspect URLError codes etc.
        let ns = raw as NSError
        let message = raw.localizedDescription

        // Network-layer URLError codes — pulled out first because
        // they show up across every provider with the same root
        // cause (radio off, captive portal, VPN drop).
        if let urlError = raw as? URLError {
            return translate(urlError: urlError, providerLabel: providerLabel)
        }

        // HTTP status codes embedded in messages — most provider
        // services throw `AppError.apiError("HTTP 401: …")` which
        // we can pattern-match.
        if let category = httpStatusCategory(from: message) {
            return forCategory(category, providerLabel: providerLabel, hint: message)
        }

        // Domain-level keyword match — catches provider-specific
        // textual signals (quota / credits / billing words).
        if let category = keywordCategory(from: message) {
            return forCategory(category, providerLabel: providerLabel, hint: message)
        }

        // NSError-domain fallbacks
        if ns.domain == NSURLErrorDomain {
            return forCategory(.networkFailure, providerLabel: providerLabel)
        }

        return forCategory(.unknown, providerLabel: providerLabel, hint: message)
    }

    /// Convenience — translate a plain string error message (e.g.
    /// when the original Error has already been stringified by an
    /// older code path).
    static func translate(_ message: String, providerLabel: String? = nil) -> FriendlyError {
        if let category = httpStatusCategory(from: message)
            ?? keywordCategory(from: message) {
            return forCategory(category, providerLabel: providerLabel, hint: message)
        }
        return forCategory(.unknown, providerLabel: providerLabel, hint: message)
    }

    // MARK: - Classifiers

    private static func httpStatusCategory(from message: String) -> FriendlyError.Category? {
        let lower = message.lowercased()
        if lower.contains("http 401") || lower.contains("status 401") || lower.contains("unauthorized") {
            return .invalidAPIKey
        }
        if lower.contains("http 402") || lower.contains("payment required") {
            return .billingRequired
        }
        if lower.contains("http 403") || lower.contains("forbidden") {
            // 403 often means "key valid but no access to this
            // resource" — could be missing entitlement / not
            // approved for realtime, etc. Treat as realtime-not-
            // available which is the most actionable mapping.
            return .realtimeNotAvailable
        }
        if lower.contains("http 404") || lower.contains("not found") {
            return .modelNotAvailable
        }
        if lower.contains("http 408") || lower.contains("timed out") || lower.contains("timeout") {
            return .timeout
        }
        if lower.contains("http 429") || lower.contains("rate limit") || lower.contains("too many requests") {
            return .rateLimit
        }
        if lower.contains("http 5") {
            // 500/502/503/504 — treat as transient network failure;
            // user retries, server side recovers.
            return .networkFailure
        }
        return nil
    }

    private static func keywordCategory(from message: String) -> FriendlyError.Category? {
        let lower = message.lowercased()

        // Section 2 — distinguish OpenAI's `insufficient_quota` from
        // a rate-limit response. Both can land on HTTP 429, so
        // checking the body's `error.type` string is the only
        // reliable signal. This check intentionally runs BEFORE
        // the rate-limit check so 429 + insufficient_quota lands
        // on the right category.
        if lower.contains("insufficient_quota") {
            return .insufficientQuota
        }
        if lower.contains("invalid_api_key") || lower.contains("incorrect api key") {
            return .invalidAPIKey
        }
        if lower.contains("account_deactivated") || lower.contains("account_suspended") {
            return .invalidAPIKey
        }
        if lower.contains("no credits") || lower.contains("zero balance") {
            return .missingCredits
        }
        if lower.contains("billing") || lower.contains("payment method") || lower.contains("payment required") {
            return .billingRequired
        }
        if lower.contains("model_not_found") || lower.contains("model is not supported") || lower.contains("invalid_model") {
            return .modelNotAvailable
        }
        if lower.contains("realtime") && lower.contains("not") {
            return .realtimeNotAvailable
        }
        // Rate-limit check runs LAST so insufficient_quota is
        // disambiguated above.
        if lower.contains("rate_limit_exceeded") || lower.contains("rate limit") {
            return .rateLimit
        }
        if lower.contains("vpn") || lower.contains("proxy") {
            return .vpnIssue
        }
        if lower.contains("service unavailable") || lower.contains("server overloaded") {
            return .providerUnavailable
        }
        return nil
    }

    private static func translate(urlError: URLError, providerLabel: String?) -> FriendlyError {
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            return forCategory(.networkFailure, providerLabel: providerLabel)
        case .timedOut:
            return forCategory(.timeout, providerLabel: providerLabel)
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            // DNS failures often correlate with corporate / VPN-only
            // routing dropping out. Surface as VPN issue because
            // "DNS lookup failed" means nothing to users.
            return forCategory(.vpnIssue, providerLabel: providerLabel)
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid:
            return forCategory(.networkFailure, providerLabel: providerLabel,
                               hint: "TLS / certificate mismatch — usually a corporate proxy or out-of-date OS.")
        default:
            return forCategory(.networkFailure, providerLabel: providerLabel,
                               hint: urlError.localizedDescription)
        }
    }

    // MARK: - Copy

    /// Build the FriendlyError for a category. Provider label
    /// (e.g. "OpenAI", "Groq") goes into the action so the user
    /// knows which Settings entry to tap.
    private static func forCategory(_ category: FriendlyError.Category,
                                    providerLabel: String? = nil,
                                    hint: String? = nil) -> FriendlyError {
        let providerName = providerLabel ?? "the active provider"

        switch category {
        case .invalidAPIKey:
            return FriendlyError(
                category: category,
                title: "API key not accepted",
                cause: "\(providerName) rejected the key. Either the key was mistyped, has been revoked, or was created for a different account.",
                action: "Open Settings → AI Providers → tap \(providerName) → paste your current key from the provider's console."
            )

        case .insufficientQuota:
            // Section 2 — explicit copy that points the user at
            // billing / project mismatch, NOT a "wait 30 s" rate
            // limit message. This is the failure mode that
            // happens AFTER a user tops up credits but the key
            // belongs to a different project than the funded one.
            return FriendlyError(
                category: category,
                title: "\(providerName) Credits or Billing Unavailable",
                cause: "Your \(providerName) key was accepted, but this account currently has no usable quota or billing access for this request. Common cause: the key belongs to a different project than the one with credits, or the project budget cap was hit.",
                action: "Open the \(providerName) console → confirm the project the API key belongs to has active billing AND has not hit its budget cap. If you topped up recently, the credit may need a few minutes to propagate."
            )

        case .missingCredits:
            return FriendlyError(
                category: category,
                title: "No credits remaining",
                cause: "\(providerName) accepted the key but your account is out of credits or has hit a quota.",
                action: "Open the \(providerName) billing page in your browser, top up credits, then come back. The key stays saved."
            )

        case .billingRequired:
            return FriendlyError(
                category: category,
                title: "Add a payment method",
                cause: "\(providerName) requires a payment method on file before the realtime endpoint becomes available, even for the free tier.",
                action: "Open the \(providerName) console → Billing → add a card. Free credit on signup usually covers the first hour."
            )

        case .modelNotAvailable:
            return FriendlyError(
                category: category,
                title: "Model not available",
                cause: "The model SpeechKey requested isn't on your \(providerName) account — typically because the model is in a preview that needs activation.",
                action: "Open the \(providerName) console and request access to the realtime model, or pick a different provider in Settings → AI Providers."
            )

        case .realtimeNotAvailable:
            return FriendlyError(
                category: category,
                title: "Realtime not enabled",
                cause: "Your \(providerName) account doesn't have access to the realtime / streaming endpoint yet.",
                action: "Switch to OpenAI Cheap, Groq, or iFLYTEK in Settings → AI Providers — those use standard endpoints that ship by default. Or request realtime access in your \(providerName) console."
            )

        case .rateLimit:
            return FriendlyError(
                category: category,
                title: "Too Many Requests",
                cause: "\(providerName) is throttling requests from your key right now. This is a transient back-off — the key itself is valid.",
                action: "Wait 30 seconds and try Start again. If this keeps happening, your plan tier may need an upgrade on the \(providerName) console."
            )

        case .providerUnavailable:
            return FriendlyError(
                category: category,
                title: "\(providerName) is down",
                cause: "The provider returned a server-side error (5xx). Their infrastructure is having a hiccup; your credentials are fine.",
                action: "Try again in a few minutes. Check the \(providerName) status page if it persists."
            )

        case .networkFailure:
            let hintText = hint.map { " (\($0))" } ?? ""
            return FriendlyError(
                category: category,
                title: "Network unavailable",
                cause: "SpeechKey couldn't reach \(providerName)\(hintText). Cellular, Wi-Fi, or a captive portal between you and the internet may have dropped.",
                action: "Check your Wi-Fi / cellular signal, then tap Reconnect in Settings → Network. If the problem persists, try toggling Airplane Mode."
            )

        case .vpnIssue:
            return FriendlyError(
                category: category,
                title: "Routing problem (VPN / proxy)",
                cause: "DNS or routing to \(providerName) failed. This is the typical failure shape when a VPN drops mid-session, a corporate proxy blocks the endpoint, or DNS isn't resolving.",
                action: "Disable the VPN, switch to a different network, or enable China Network Mode in Settings → Network if you're behind the Great Firewall."
            )

        case .timeout:
            return FriendlyError(
                category: category,
                title: "Provider didn't respond in time",
                cause: "\(providerName) accepted the request but didn't reply within the timeout window. Common during global API incidents or slow cellular.",
                action: "Tap Reconnect in Settings → Network. If repeated, check status.\(providerLabel?.lowercased().replacingOccurrences(of: " ", with: "") ?? "openai").com for an active incident."
            )

        case .unknown:
            let hintText = hint.map { " — \($0)" } ?? ""
            return FriendlyError(
                category: category,
                title: "Something didn't work",
                cause: "SpeechKey hit an unexpected error\(hintText). The session was closed cleanly so nothing's broken — we just don't have a specific cause yet.",
                action: "Try Reconnect in Settings → Network. If it happens repeatedly, tap Save Diagnostics and share the report — the next release can map the pattern."
            )
        }
    }
}
