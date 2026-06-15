import Foundation

/// Phase 4 — terminology layer.
///
/// A glossary entry is a single trilingual record: the Chinese
/// source term and its preferred English and German renderings,
/// plus an optional free-text note. Entries are user-editable
/// through the Settings → Glossary screen and persisted to
/// UserDefaults as a JSON array via `GlossaryStore`.
///
/// The store fans entries into the MT system prompts the
/// iFLYTEK Hybrid pipeline sends to gpt-4o-mini so that:
///
///   * Recognition artefacts get corrected ("Marques" → "Markus")
///   * Company / product names land consistently ("博世" → "Bosch")
///   * Internal codenames survive the round-trip (PCP51, ist_open)
///   * Domain jargon stays domain-faithful (e.g. SiC inverter
///     terminology, not generic synonyms)
///
/// Trilingual rather than per-language so the user maintains
/// one row per concept, not three; the prompt builder reads the
/// row from whichever language perspective the current MT call
/// needs (ZH→EN reads `zh` + `en`; EN→DE reads `en` + `de`).
struct GlossaryEntry: Codable, Identifiable, Equatable {
    let id: UUID
    var zh: String
    var en: String
    var de: String
    /// Comma-separated list of common speech-recognition variants
    /// for this term. Example: "Max, Marques, Marquez, Marks" for
    /// `en="Markus"`. Used both as a prompt hint (so gpt-4o-mini
    /// knows to coerce them) and as a deterministic post-MT
    /// find/replace pass (so the correction happens even when the
    /// LLM doesn't take the hint).
    var aliases: String
    /// Free-text disambiguation — e.g. "VP Power Electronics
    /// UAES", "Project Bosch×UAES Q4 2026". Surfaced in the
    /// Settings UI but NOT injected into the MT prompt to keep
    /// token budget tight.
    var notes: String

    init(id: UUID = UUID(),
         zh: String,
         en: String,
         de: String,
         aliases: String = "",
         notes: String = "") {
        self.id = id
        self.zh = zh
        self.en = en
        self.de = de
        self.aliases = aliases
        self.notes = notes
    }

    /// Aliases parsed and trimmed. Drops empty fragments so a
    /// stray comma doesn't add a no-op rule.
    var aliasList: [String] {
        aliases
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Backwards-compatible Codable

    /// Custom decode so entries saved by an earlier build (no
    /// `aliases` field) decode cleanly with an empty default —
    /// instead of throwing and wiping the user's existing glossary
    /// on first launch after the upgrade.
    private enum CodingKeys: String, CodingKey {
        case id, zh, en, de, aliases, notes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        zh = try c.decodeIfPresent(String.self, forKey: .zh) ?? ""
        en = try c.decodeIfPresent(String.self, forKey: .en) ?? ""
        de = try c.decodeIfPresent(String.self, forKey: .de) ?? ""
        aliases = try c.decodeIfPresent(String.self, forKey: .aliases) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }

    /// `true` if the entry has nothing translatable. Used by the
    /// store to skip blank rows the user added but never filled
    /// in.
    var isEmpty: Bool {
        zh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        en.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        de.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
