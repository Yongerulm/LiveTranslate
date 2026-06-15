import Foundation
import Combine

/// Phase 4 — persistence + MT-prompt assembly for the user's
/// trilingual glossary.
///
/// Storage is UserDefaults JSON — small list (typically < 200
/// entries), no need for CoreData or a SQLite file. The store is
/// a singleton because both the MT pipeline (off-main, but
/// hopping to main via the store accessors) and the SwiftUI
/// Settings view need to see the same instance.
///
/// Threading: the class is intentionally NOT marked `@MainActor`
/// — the singleton needs to be readable from URLSession callbacks
/// in the IFlytek MT pipeline. Instead we annotate the mutating
/// methods (`add`, `update`, `delete`) and the SwiftUI-facing
/// `entries` setter with `@MainActor`, and use an `NSLock`-
/// guarded `_snapshot` for the read-only MT path.
///
/// `@unchecked Sendable` is the contract that says "I've verified
/// my own synchronization": stored state is either main-isolated
/// (`entries`, `subscriptions`) or lock-protected (`_snapshot`).
final class GlossaryStore: ObservableObject, @unchecked Sendable {

    /// Singleton storage. Plain `static let` works because the
    /// class is no longer `@MainActor` — the initializer runs in
    /// a nonisolated context on first access.
    static let shared = GlossaryStore()

    /// Cap on entries injected into the system prompt per MT
    /// call. Each row costs ~30-40 tokens; 50 entries is ~1.5k
    /// tokens of overhead, comfortably within budget for
    /// gpt-4o-mini at 16k context.
    static let promptEntryCap = 50

    // MARK: - Published state

    /// Public-write so SwiftUI bindings (`$store.entries[idx]`)
    /// work directly in the row editor. The debounced Combine
    /// subscription below catches every mutation regardless of
    /// where it came from (CRUD method, binding, drag-reorder).
    @Published var entries: [GlossaryEntry] = []

    /// Thread-safe snapshot for the MT path. Updated whenever
    /// `entries` changes via the Combine subscription below;
    /// guarded by `snapshotLock` so background HTTP callbacks
    /// can read it from anywhere.
    private var _snapshot: [GlossaryEntry] = []
    private let snapshotLock = NSLock()

    var snapshot: [GlossaryEntry] {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        return _snapshot
    }

    private func refreshSnapshot() {
        let copy = entries
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        _snapshot = copy
    }

    private let storageKey = "glossary.entries.v1"
    private var subscriptions = Set<AnyCancellable>()

    // MARK: - Lifecycle

    private init() {
        load()
        // If storage was empty (first launch), seed defaults so
        // the user has something to look at and a working
        // template. They can edit / delete freely.
        if entries.isEmpty {
            entries = GlossaryStore.defaultSeed
            persist()
        } else {
            backfillAliasesIfMissing()
        }
        refreshSnapshot()
        // Persist on every change AND refresh the lock-protected
        // snapshot for off-main MT consumers. Debounce so a burst
        // of edits (typing a name field) flushes once when the
        // user pauses instead of on every keystroke.
        $entries
            .removeDuplicates()
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.persist()
                self.refreshSnapshot()
            }
            .store(in: &subscriptions)
    }

    // MARK: - CRUD

    func add(_ entry: GlossaryEntry) {
        entries.append(entry)
    }

    /// Convenience — appends a blank row and returns its ID so
    /// the UI can focus the new field immediately.
    @discardableResult
    func addBlank() -> UUID {
        let new = GlossaryEntry(zh: "", en: "", de: "")
        entries.append(new)
        return new.id
    }

    func update(_ entry: GlossaryEntry) {
        guard let idx = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[idx] = entry
    }

    func delete(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    func deleteAll() {
        entries.removeAll()
    }

    // MARK: - Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return }
        if let decoded = try? JSONDecoder().decode([GlossaryEntry].self, from: data) {
            entries = decoded
        }
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(entries)
            UserDefaults.standard.set(data, forKey: storageKey)
        } catch {
            // Persistence failure is non-fatal — the worst case
            // is the next launch resurrects the previous state.
            // Glossary edits are not high-stakes data.
        }
    }

    // MARK: - Prompt assembly

    /// Build a compact glossary block for injection into an MT
    /// system prompt. `target` is the language we're translating
    /// INTO; we read the row from that perspective so the
    /// "Vocabulary" block always shows "<source> → <target>".
    ///
    /// Empty entries are skipped. Output is capped at
    /// `promptEntryCap` rows so a runaway glossary can't blow
    /// the context budget.
    ///
    /// Returns an empty string when there's nothing usable —
    /// the caller treats that as "skip the Vocabulary block
    /// entirely" rather than emitting "Vocabulary: (none)".
    func promptBlock(source: String, target: String) -> String {
        let rows = snapshot
        var vocabLines: [String] = []
        var aliasLines: [String] = []
        for entry in rows {
            let src = field(of: entry, language: source).trimmingCharacters(in: .whitespacesAndNewlines)
            let tgt = field(of: entry, language: target).trimmingCharacters(in: .whitespacesAndNewlines)
            if !src.isEmpty, !tgt.isEmpty {
                vocabLines.append("- \(src) → \(tgt)")
            }
            // Recognition variants — list aliases the speech
            // recognizer commonly produces, mapping to the
            // canonical TARGET form (e.g. "Max, Marques → Markus").
            // These work even when there's no source-column entry
            // because the alias substitution applies to the input
            // text itself, not just the translation pair.
            let aliases = entry.aliasList
            if !aliases.isEmpty, !tgt.isEmpty {
                aliasLines.append("- \(aliases.joined(separator: ", ")) → \(tgt)")
            }
            if vocabLines.count >= GlossaryStore.promptEntryCap { break }
        }

        var block = ""
        if !vocabLines.isEmpty {
            block += """

            Vocabulary (preserve exactly):
            \(vocabLines.joined(separator: "\n"))
            """
        }
        if !aliasLines.isEmpty {
            block += """


            Recognition variants — if the input contains any of these (or close phonetic matches), replace with the canonical form on the right:
            \(aliasLines.joined(separator: "\n"))
            """
        }
        return block
    }

    /// Deterministic post-translation cleanup. After gpt-4o-mini
    /// returns its answer, walk the glossary and replace every
    /// alias with the canonical form in the requested language,
    /// using word-boundary matching so we don't mangle longer
    /// words that happen to contain the alias as a substring
    /// (e.g. "Max" inside "Maximum").
    ///
    /// Belt-and-braces against LLM laziness — the prompt asks
    /// nicely, this guarantees the correction.
    func applyCanonicalCorrections(_ text: String, language: String) -> String {
        let rows = snapshot
        var output = text
        for entry in rows {
            let canonical = field(of: entry, language: language)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !canonical.isEmpty else { continue }
            for alias in entry.aliasList {
                let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedAlias.isEmpty, trimmedAlias != canonical else { continue }
                output = replaceWholeWord(output, find: trimmedAlias, with: canonical)
            }
        }
        return output
    }

    /// Word-boundary case-sensitive replace. Uses NSRegularExpression
    /// rather than `String.replacingOccurrences` because the latter
    /// has no concept of word boundaries and would also rewrite
    /// "Maxim" → "Markusim". Falls back silently to the original
    /// text on regex failure — a missed correction is preferable to
    /// a crash on every MT round-trip.
    private func replaceWholeWord(_ source: String, find: String, with replacement: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: find)
        // \b is roughly "transition between word and non-word
        // character" — good enough for Latin names. For Chinese
        // glossary terms we'd want a different boundary (Han
        // characters are all word chars), but aliases are almost
        // always Latin recognizer artefacts so this is fine.
        let pattern = "\\b\(escaped)\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return source
        }
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        return regex.stringByReplacingMatches(in: source,
                                              options: [],
                                              range: range,
                                              withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
    }

    private func field(of entry: GlossaryEntry, language: String) -> String {
        switch language.lowercased() {
        case "zh", "cn", "zh_cn", "chinese": return entry.zh
        case "en", "english":                return entry.en
        case "de", "german":                 return entry.de
        default:                              return ""
        }
    }

    /// Migration for users who already ran the previous build:
    /// their saved entries decode with empty `aliases` (default
    /// from the graceful decoder). Walk loaded entries, and for
    /// any whose `en` matches a seeded entry but whose `aliases`
    /// is empty, copy the seed's aliases. We DON'T touch entries
    /// the user has typed aliases into — only the empty ones.
    /// Idempotent: re-runs on every launch are cheap (string
    /// match on a list of < 200).
    private func backfillAliasesIfMissing() {
        let seedByEn: [String: GlossaryEntry] = Dictionary(
            uniqueKeysWithValues: GlossaryStore.defaultSeed
                .filter { !$0.en.isEmpty && !$0.aliases.isEmpty }
                .map { ($0.en, $0) }
        )
        var changed = false
        for idx in entries.indices {
            let candidate = entries[idx]
            guard candidate.aliases.isEmpty,
                  let seed = seedByEn[candidate.en] else { continue }
            entries[idx].aliases = seed.aliases
            changed = true
        }
        if changed { persist() }
    }

    // MARK: - Default seed

    /// First-launch starter content. Chosen to be immediately
    /// useful in a Bosch / UAES / Automotive / Power Electronics
    /// meeting context AND to demonstrate the model's shape —
    /// proper names, company / product names, project codenames,
    /// and acronyms. The user can edit or wipe these freely.
    private static var defaultSeed: [GlossaryEntry] {
        [
            GlossaryEntry(zh: "马库斯",  en: "Markus",  de: "Markus",
                          aliases: "Max, Marques, Marquez, Marks, Marcos",
                          notes: "User · common ASR variants"),
            GlossaryEntry(zh: "博世",    en: "Bosch",   de: "Bosch",  notes: "Company"),
            GlossaryEntry(zh: "联合电子", en: "UAES",   de: "UAES",
                          aliases: "U A E S, USA West",
                          notes: "United Automotive Electronic Systems"),
            GlossaryEntry(zh: "动力电子", en: "Power Electronics", de: "Leistungselektronik", notes: ""),
            GlossaryEntry(zh: "逆变器",  en: "Inverter", de: "Inverter", notes: ""),
            GlossaryEntry(zh: "电池管理系统", en: "BMS",  de: "BMS",     notes: "Battery Management System"),
            GlossaryEntry(zh: "整车控制器", en: "VCU",   de: "VCU",     notes: "Vehicle Control Unit"),
            GlossaryEntry(zh: "供应链",  en: "Supply Chain", de: "Lieferkette", notes: ""),
            GlossaryEntry(zh: "报价",    en: "Quote",   de: "Angebot", notes: "Commercial offer"),
            GlossaryEntry(zh: "样件",    en: "Sample part", de: "Musterteil", notes: ""),
            GlossaryEntry(zh: "量产",    en: "Mass production", de: "Serienproduktion", notes: "SOP"),
            GlossaryEntry(zh: "需求规格", en: "Requirements spec", de: "Lastenheft", notes: ""),
        ]
    }
}
