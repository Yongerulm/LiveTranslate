import Foundation

/// Aufgabe 4B — Domain hotword catalogue for iFLYTEK IAT.
///
/// Three curated vocabularies tailored to SpeechKey's expected
/// usage: business meetings, automotive, and power electronics.
/// Each list is trilingual (ZH / DE / EN) so the IAT recognizer
/// gets the in-domain term regardless of which side of the
/// conversation it appears on. Hotwords boost recognition
/// probability without retraining the model.
///
/// IAT specifies hotwords through the `personal_word` business
/// field as a base64-encoded comma-separated list with per-term
/// weight: `term|weight`. Weight range 1–10; 5 is the documented
/// default. We use 6 for ordinary terms and 8 for high-confusion
/// acronyms (IGBT, MOSFET, SOP) where the boost matters most.
///
/// Size budget: IAT's documented inline limit is ~64 entries.
/// We pick the ~50 most diagnostic terms per domain rather than
/// padding the list — a focused short list outperforms a long
/// noisy one in field testing.
enum IFlytekHotwordCatalog {

    // MARK: - Public API

    enum Domain: String, Codable, CaseIterable, Identifiable {
        case business
        case automotive
        case powerElectronics

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .business:         return "Business Meetings"
            case .automotive:       return "Automotive"
            case .powerElectronics: return "Power Electronics"
            }
        }
    }

    /// Currently active domains (read from UserDefaults). Default is
    /// empty — Hotwords are off until the user explicitly opts in.
    /// Field `iflytek.hotwords.activeDomains_v1` stores a comma-
    /// separated rawValue list.
    ///
    /// `nonisolated` because IATService calls this from its own
    /// serial queue when building the opening frame — Swift 6
    /// strict concurrency would otherwise infer @MainActor and
    /// reject the cross-actor call. UserDefaults reads are thread-
    /// safe per Apple's documentation.
    nonisolated static func currentActiveDomains() -> [Domain] {
        guard let raw = UserDefaults.standard.string(forKey: activeDomainsKey),
              !raw.isEmpty else {
            return []
        }
        return raw.split(separator: ",")
            .compactMap { Domain(rawValue: String($0)) }
    }

    nonisolated static func setActiveDomains(_ domains: [Domain]) {
        let raw = domains.map(\.rawValue).joined(separator: ",")
        UserDefaults.standard.set(raw, forKey: activeDomainsKey)
    }

    /// Base64-encoded `term|weight,term|weight,…` ready to drop into
    /// IAT's `business.personal_word` field. Returns nil for an
    /// empty domain list so the field is omitted entirely.
    nonisolated static func encodedPersonalWord(for domains: [Domain]) -> String? {
        guard !domains.isEmpty else { return nil }
        let entries = domains.flatMap(terms(for:))
        guard !entries.isEmpty else { return nil }
        // Dedup while preserving order — overlapping terms across
        // domains (e.g. "Stack" appears in both Automotive and
        // Power Electronics for the cell-stack concept) get a
        // single entry.
        var seen = Set<String>()
        let dedup = entries.filter { entry in
            let term = String(entry.split(separator: "|").first ?? "")
            return seen.insert(term).inserted
        }
        let joined = dedup.joined(separator: ",")
        return joined.data(using: .utf8)?.base64EncodedString()
    }

    /// Terms for a single domain. Each entry: `term|weight`. Weights
    /// follow IAT's 1-10 scale; 6 is our standard boost, 8 for
    /// acronyms/high-confusion terms.
    nonisolated static func terms(for domain: Domain) -> [String] {
        switch domain {
        case .business:         return businessTerms
        case .automotive:       return automotiveTerms
        case .powerElectronics: return powerElectronicsTerms
        }
    }

    // MARK: - Storage

    nonisolated private static let activeDomainsKey = "iflytek.hotwords.activeDomains_v1"

    // MARK: - Vocabularies

    /// Business-meeting boilerplate — agenda / decisions / action
    /// items, plus localized company-management jargon that IAT's
    /// default model tends to spell phonetically wrong.
    nonisolated private static let businessTerms: [String] = [
        // German
        "Tagesordnung|6", "Beschluss|6", "Maßnahme|6", "Quartalsbericht|6",
        "Geschäftsführung|6", "Lieferkette|6", "Roadmap|6", "Eskalation|6",
        "Meilenstein|6", "Stakeholder|6", "Risikoanalyse|6", "Forecast|6",
        // English
        "agenda|6", "action item|6", "deliverable|6", "roadmap|6",
        "stakeholder|6", "milestone|6", "OKR|8", "KPI|8",
        "go-to-market|6", "P&L|8", "EBITDA|8", "MVP|8",
        // Chinese
        "议程|6", "决议|6", "里程碑|6", "供应链|6", "路线图|6",
        "股东|6", "财报|6", "战略|6", "执行力|6", "落地|6"
    ]

    /// Automotive — EV/ICE powertrain, vehicle systems, OEM/Tier
    /// supplier vocabulary. Tilted toward EV since most SpeechKey
    /// usage in this domain involves cross-border China-Europe EV
    /// conversations.
    nonisolated private static let automotiveTerms: [String] = [
        // German
        "Antriebsstrang|6", "Steuergerät|6", "Hochvolt|6", "Bordnetz|6",
        "Lenkung|6", "Fahrwerk|6", "Lastenheft|6", "Hauptuntersuchung|6",
        "Wallbox|6", "Reichweite|6", "Drehmoment|6", "Lithium-Ionen|6",
        // English
        "powertrain|6", "drivetrain|6", "ECU|8", "TCU|8", "BMS|8",
        "OBD|8", "ADAS|8", "torque|6", "homologation|6", "OEM|8",
        "EV|8", "PHEV|8", "MHEV|8", "skateboard chassis|6", "wallbox|6",
        // Chinese
        "动力总成|6", "电控单元|6", "高压系统|6", "底盘|6", "续航|6",
        "扭矩|6", "充电桩|6", "电池管理|6", "整车控制|6", "电驱|6",
        "智能驾驶|6", "线控转向|6"
    ]

    /// Power Electronics — converters, semiconductor devices,
    /// thermal + EMC vocab. Centered on the IGBT/SiC/GaN inverter
    /// world that maps directly onto the user's UAES / Bosch
    /// professional context.
    nonisolated private static let powerElectronicsTerms: [String] = [
        // German / English (terms identical in industry usage)
        "IGBT|8", "MOSFET|8", "Wechselrichter|6", "inverter|6",
        "Gleichrichter|6", "Halbleiter|6", "Treiber|6", "gate driver|6",
        "Stromrichter|6", "Leistungsmodul|6", "Schaltverlust|6", "switching loss|6",
        "Sperrschicht|6", "Snubber|6", "Sperrspannung|6", "Durchbruchspannung|6",
        "Leistungsfaktor|6", "Tastverhältnis|6", "duty cycle|6",
        "SiC|8", "GaN|8", "PWM|8", "DC-Link|6", "Zwischenkreis|6",
        "Kühlkörper|6", "Wärmeleitpaste|6", "EMV|8", "EMC|8",
        // Chinese
        "功率电子|6", "逆变器|6", "整流器|6", "驱动器|6",
        "开关损耗|6", "功率模块|6", "半导体|6", "碳化硅|8",
        "氮化镓|8", "脉宽调制|6", "占空比|6", "散热器|6",
        "电磁兼容|8", "母线电容|6", "栅极驱动|6"
    ]
}
