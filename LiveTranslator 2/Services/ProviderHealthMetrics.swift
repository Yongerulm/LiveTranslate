import Foundation

/// Section 3 (Phase 3) — persistence layer for Provider Health
/// metrics: last-test timestamps per provider, last-test overall
/// status. Stored in UserDefaults so the result persists across
/// app launches and the Health screen can show "tested 2 hours ago"
/// without re-running the test.
///
/// Deliberately a small struct rather than a singleton — instances
/// share UserDefaults so there's no state to coordinate.
struct ProviderHealthMetrics {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Last-test timestamp

    func lastTested(provider: RealtimeProviderID) -> Date? {
        let value = defaults.double(forKey: Self.lastTestedKey(provider))
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    func recordTested(provider: RealtimeProviderID, date: Date = Date()) {
        defaults.set(date.timeIntervalSince1970, forKey: Self.lastTestedKey(provider))
    }

    // MARK: - Last-test overall status

    func lastOverall(provider: RealtimeProviderID) -> ProviderHealthTester.Report.Overall? {
        guard let raw = defaults.string(forKey: Self.lastOverallKey(provider)) else { return nil }
        switch raw {
        case "green":  return .green
        case "yellow": return .yellow
        case "red":    return .red
        default:       return nil
        }
    }

    func recordOverall(provider: RealtimeProviderID, overall: ProviderHealthTester.Report.Overall) {
        let raw: String = {
            switch overall {
            case .green:  return "green"
            case .yellow: return "yellow"
            case .red:    return "red"
            }
        }()
        defaults.set(raw, forKey: Self.lastOverallKey(provider))
    }

    // MARK: - Convenience: record a full report

    func record(_ report: ProviderHealthTester.Report) {
        recordTested(provider: report.provider, date: report.lastTestedAt)
        recordOverall(provider: report.provider, overall: report.overall)
    }

    // MARK: - API key prefix masking

    /// Safe-to-display preview of a key. We surface the first 5 and
    /// last 4 characters joined with ellipsis — enough to confirm
    /// "yes this is the key I pasted" without exposing the full
    /// credential to shoulder-surfers or accidental screenshots.
    ///
    /// Example: `sk-pr…ab12`
    static func keyPrefix(_ key: String?) -> String {
        guard let key, !key.isEmpty else { return "—" }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 12 else { return "•••\(trimmed.suffix(2))" }
        let prefix = trimmed.prefix(5)
        let suffix = trimmed.suffix(4)
        return "\(prefix)…\(suffix)"
    }

    // MARK: - Storage keys

    private static func lastTestedKey(_ p: RealtimeProviderID) -> String {
        "providerHealth.lastTestedAt.\(p.rawValue)_v1"
    }
    private static func lastOverallKey(_ p: RealtimeProviderID) -> String {
        "providerHealth.lastOverall.\(p.rawValue)_v1"
    }
}
