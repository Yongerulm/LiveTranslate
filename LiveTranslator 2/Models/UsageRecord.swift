import Foundation

/// One row in the persisted usage log. Stored verbatim on disk so the
/// schema must stay backwards-compatible — only **add** optional fields,
/// don't remove or rename existing ones.
struct UsageRecord: Identifiable, Codable, Equatable {
    let id: UUID
    var date: Date
    var feature: String
    /// Model identifier as the service knew it at the time of the
    /// session — e.g. "gpt-realtime-translate", "iflytek-iat-xftrans",
    /// "groq-whisper-turbo+llama-3.1-8b-instant". Useful for forensic
    /// review of historical sessions.
    var model: String
    var duration: TimeInterval
    var estimatedCost: Decimal

    // MARK: - Added fields (optional, default-decoded for old records)

    /// Provider rawValue used for the session. `nil` for rows logged
    /// before this field was introduced. Drives the per-provider
    /// breakdown in the Usage Settings screen.
    var providerID: String?

    /// Human-readable provider label including mode where relevant —
    /// e.g. "OpenAI Realtime", "Groq (Fast)", "iFLYTEK Live". Falls
    /// back to `model` in the UI if absent.
    var providerLabel: String?
}

/// Aggregate roll-up presented in Settings → Usage & Costs.
struct UsageSummary: Equatable {
    var todayCost: Decimal
    var monthlyCost: Decimal
    var totalCost: Decimal
    var totalDuration: TimeInterval
    var sessionCount: Int
    /// Per-provider breakdown — used to render the "by provider" rows
    /// in Settings. Sorted by descending monthly cost so the user sees
    /// their most-expensive provider first.
    var byProvider: [ProviderUsageGroup] = []
}

/// Single bucket in the per-provider breakdown.
struct ProviderUsageGroup: Identifiable, Equatable {
    /// Stable identity for SwiftUI lists. Same as `providerLabel`.
    var id: String { providerLabel }
    let providerLabel: String
    let sessionCount: Int
    let totalDuration: TimeInterval
    let todayCost: Decimal
    let monthlyCost: Decimal
    let totalCost: Decimal
}
