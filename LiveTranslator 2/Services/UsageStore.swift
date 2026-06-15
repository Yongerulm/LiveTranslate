import Foundation

/// Persists each translation session as a `UsageRecord` and computes
/// roll-ups for the Settings → Usage & Costs screen.
///
/// Cost model:
/// -----------
/// Each provider has its own rate, dialed in from public price sheets
/// (or "negligible while inside the free tier" for iFLYTEK). The
/// pricing table lives in `ProviderRate` below so it's easy to keep
/// current as upstream prices change. Numbers are **local estimates**
/// — actual provider bills will differ slightly (especially per-token
/// metering for Llama, where input/output ratios depend on transcript
/// length). The estimate's job is "show me which provider is eating
/// my budget", not "audit the invoice".
final class UsageStore {
    static let shared = UsageStore()

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue = DispatchQueue(label: "com.speechkey.usage", qos: .utility)

    private init() {
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Public API

    func loadRecords() async -> [UsageRecord] {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self = self else { continuation.resume(returning: []); return }
                continuation.resume(returning: self.loadRecordsUnlocked())
            }
        }
    }

    /// New, provider-aware entry point. The view model passes the
    /// concrete provider used so we can apply the correct per-minute
    /// rate. `mode` is optional context (e.g. Groq's "fast" vs
    /// "quality" preset, which have very different prices).
    func recordTranslationSession(
        date: Date,
        duration: TimeInterval,
        provider: RealtimeProviderID,
        mode: String?,
        modelDescriptor: String
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self = self else { continuation.resume(); return }
                let rate = ProviderRate.ratePerMinute(provider: provider, mode: mode)
                let minutes = Decimal(duration / 60.0)
                let record = UsageRecord(
                    id: UUID(),
                    date: date,
                    feature: "Realtime Translation",
                    model: modelDescriptor,
                    duration: duration,
                    estimatedCost: minutes * rate,
                    providerID: provider.rawValue,
                    providerLabel: ProviderRate.label(provider: provider, mode: mode)
                )
                var records = self.loadRecordsUnlocked()
                records.insert(record, at: 0)
                self.saveRecordsUnlocked(records)
                continuation.resume()
            }
        }
    }

    func loadSummary(now: Date = Date()) async -> UsageSummary {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self = self else {
                    continuation.resume(returning: UsageSummary(
                        todayCost: 0, monthlyCost: 0, totalCost: 0,
                        totalDuration: 0, sessionCount: 0
                    ))
                    return
                }
                continuation.resume(returning: self.computeSummaryUnlocked(now: now))
            }
        }
    }

    // MARK: - Roll-up computation

    private func computeSummaryUnlocked(now: Date) -> UsageSummary {
        let records = loadRecordsUnlocked()
        let calendar = Calendar.current
        let nowYear = calendar.component(.year, from: now)
        let nowMonth = calendar.component(.month, from: now)

        var todayCost = Decimal(0)
        var monthlyCost = Decimal(0)
        var totalCost = Decimal(0)
        var totalDuration: TimeInterval = 0

        // Per-provider buckets. Keyed by the human-readable label so
        // sessions logged with different providerIDs but same display
        // string roll up cleanly (e.g. unlabeled legacy rows fall
        // back to "Unknown").
        struct Bucket {
            var sessionCount: Int = 0
            var totalDuration: TimeInterval = 0
            var todayCost: Decimal = 0
            var monthlyCost: Decimal = 0
            var totalCost: Decimal = 0
        }
        var buckets: [String: Bucket] = [:]

        for record in records {
            totalCost += record.estimatedCost
            totalDuration += record.duration

            let isToday = calendar.isDate(record.date, inSameDayAs: now)
            let isThisMonth = calendar.component(.year, from: record.date) == nowYear
                              && calendar.component(.month, from: record.date) == nowMonth
            if isToday { todayCost += record.estimatedCost }
            if isThisMonth { monthlyCost += record.estimatedCost }

            // Per-provider accumulator. Fall back to model string if
            // an old record predates the providerLabel field.
            let key = record.providerLabel ?? record.model
            var bucket = buckets[key] ?? Bucket()
            bucket.sessionCount += 1
            bucket.totalDuration += record.duration
            bucket.totalCost += record.estimatedCost
            if isToday { bucket.todayCost += record.estimatedCost }
            if isThisMonth { bucket.monthlyCost += record.estimatedCost }
            buckets[key] = bucket
        }

        // Sort by descending monthly cost so the heaviest spender is
        // at the top of the Settings list.
        let groups: [ProviderUsageGroup] = buckets
            .map { label, b in
                ProviderUsageGroup(
                    providerLabel: label,
                    sessionCount: b.sessionCount,
                    totalDuration: b.totalDuration,
                    todayCost: b.todayCost,
                    monthlyCost: b.monthlyCost,
                    totalCost: b.totalCost
                )
            }
            .sorted { $0.monthlyCost > $1.monthlyCost }

        return UsageSummary(
            todayCost: todayCost,
            monthlyCost: monthlyCost,
            totalCost: totalCost,
            totalDuration: totalDuration,
            sessionCount: records.count,
            byProvider: groups
        )
    }

    // MARK: - Persistence

    private var storeURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeechKey", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("usage.json")
    }

    private func loadRecordsUnlocked() -> [UsageRecord] {
        guard let data = try? Data(contentsOf: storeURL) else { return [] }
        return (try? decoder.decode([UsageRecord].self, from: data)) ?? []
    }

    private func saveRecordsUnlocked(_ records: [UsageRecord]) {
        guard let data = try? encoder.encode(records) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}

// MARK: - Provider rate table

/// Per-(provider, mode) cost lookup. Rates are USD per minute of
/// recorded session duration. They're approximate — for providers
/// like Groq that bill per-token, we model the average translation
/// session (≈10 sec utterances, ≈50 tokens out per minute of audio)
/// to get a "feel" cost. The actual invoice will differ but the
/// relative ordering between providers is correct.
///
/// Update these when upstream prices change.
enum ProviderRate {

    static func ratePerMinute(provider: RealtimeProviderID, mode: String?) -> Decimal {
        switch provider {
        case .openAI:
            // gpt-realtime-translate roughly $0.06/min input audio
            // + $0.24/min output audio. The translation use-case is
            // ~equal input/output so blended ≈ $0.30/min.
            return Decimal(string: "0.30") ?? 0

        case .openAITranscribe:
            // gpt-4o-mini-transcribe ≈ $0.003/min audio input.
            // gpt-4o-mini chat for translation ≈ $0.0001 per typical
            // utterance, ~50 utterances per minute = $0.005/min.
            // Blended ≈ $0.008/min — about 40× cheaper than .openAI.
            // (The cost ratio shifts with audio density; this is a
            // conservative estimate that prefers over- to under-counting.)
            return Decimal(string: "0.008") ?? 0

        case .iflytek:
            // Inside the free quota (500k IAT chars/day, 1M xftrans
            // chars/total at registration) the marginal cost is zero.
            // Above quota, ~$0.001/min. We model the typical case
            // (within free) as a negligible non-zero so the row still
            // appears in the breakdown.
            return Decimal(string: "0.001") ?? 0

        case .groq:
            // Mode "quality": whisper-large-v3 ($0.111/hr ≈
            // $0.00185/min) + llama-3.3-70b-versatile (~$0.0002/min
            // for typical translation token volume) ≈ $0.002/min.
            // Mode "fast": whisper-large-v3-turbo ($0.04/hr ≈
            // $0.000666/min) + llama-3.1-8b-instant (~$0.00003/min)
            // ≈ $0.0007/min.
            if mode == "quality" {
                return Decimal(string: "0.0020") ?? 0
            }
            return Decimal(string: "0.0007") ?? 0

        case .gemini:
            // Gemini Live audio is ~$0.30/min input + $1/min output;
            // blended ≈ $0.50/min. Currently hidden in the UI but
            // priced here for completeness.
            return Decimal(string: "0.50") ?? 0

        case .qwen:
            // Qwen3.5-LiveTranslate-Flash: 12.5 tokens/sec of audio in
            // *and* out, so ~1500 tokens/min audio in + ~1500 out.
            // List price for the qwen3-livetranslate-flash-realtime
            // model is ~$0.0006/1K input tokens + ~$0.0024/1K output
            // tokens for audio (DashScope international rates as of
            // 2026-05). Blended ≈ $0.005/min. We round to a slightly
            // conservative $0.006 to prefer over- to under-counting.
            return Decimal(string: "0.006") ?? 0

        case .anthropic, .elevenLabs, .miniMax, .deepSeek:
            // Not a per-translation-minute biller via this code path.
            // ElevenLabs/MiniMax are TTS-only voice engines (billed
            // per character on a separate ledger), Anthropic is
            // scaffolded, DeepSeek is a chat-completions plugin
            // (billed per token via OpenAI-compatible accounting
            // we don't track here yet).
            return 0
        }
    }

    /// Human label for the per-provider Usage row. Includes mode for
    /// providers that meaningfully differ across modes (Groq Fast vs
    /// Quality is a ~3× cost difference).
    static func label(provider: RealtimeProviderID, mode: String?) -> String {
        switch provider {
        case .openAI:           return "OpenAI Realtime"
        case .openAITranscribe: return "OpenAI Cheap (Transcribe + Mini)"
        case .iflytek:          return "iFLYTEK Live"
        case .groq:
            switch mode {
            case "quality":     return "Groq (Quality)"
            default:            return "Groq (Fast)"
            }
        case .gemini:           return "Google Gemini Live"
        case .anthropic:        return "Anthropic Claude"
        case .qwen:             return "Qwen3.5-LiveTranslate-Flash"
        case .elevenLabs:       return "ElevenLabs (Voice Engine)"
        case .miniMax:          return "MiniMax (Voice Engine)"
        case .deepSeek:         return "DeepSeek (MT Engine)"
        }
    }
}
