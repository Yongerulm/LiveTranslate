import Foundation

/// Centralized deduplication layer for transcript deltas flowing from
/// the various realtime services into the live transcript model.
///
/// Why a separate ingest layer:
/// ----------------------------
/// Historically each provider service (OpenAI, iFLYTEK, Groq) maintained
/// its own `lastDeliveredNormalized` field to drop exact-duplicate emits.
/// That worked for **same-session** duplicates but failed across:
///
///   * Provider switches (a stale callback from the OUTGOING service
///     arrives just after the user picked a new one; service A's
///     dedup state is irrelevant because service B has its own.)
///   * iFLYTEK session rotations every ~7s (we flush a partial-text
///     fragment, then the freshly-opened IAT session re-recognizes
///     overlapping audio and emits the same fragment again.)
///   * Snapshot restore on cold launch (the persisted last segment +
///     the first incoming delta can be identical.)
///   * App lifecycle bounces (background → foreground → reconnect →
///     server replays the tail of the previous turn.)
///
/// `TranscriptIngest` lives in front of `LiveTranscript.append(_:)` and
/// performs the dedup at a single, observable point in the pipeline.
/// Each delta is keyed by `(provider, role, normalizedText)` and rejected
/// if the same key was seen within the last 1.5 seconds.
///
/// Lifecycle:
/// ----------
/// - `shouldAccept(_:provider:role:)` returns false ⇒ drop, do not append.
/// - `resetAll()` clears the entire history; call on provider switch.
/// - `reset(provider:)` clears just one provider's history; call on
///   session refresh / drift recovery.
///
/// Thread model: pinned to `@MainActor` because the consumer
/// (`TranslationViewModel` delegate methods) is `@MainActor` and the
/// LiveTranscript mutations downstream are too. No internal locking
/// needed.
@MainActor
final class TranscriptIngest {

    /// Whether this delta represents the source (user speech recognized
    /// in source language) or the target (translated text).
    enum Role: String {
        case input
        case output
    }

    private struct DeltaRecord {
        let normalized: String
        let provider: RealtimeProviderID
        let role: Role
        let timestamp: Date
    }

    /// Ring buffer of recently-accepted deltas. 16 entries is plenty —
    /// at our delivery rate (one delta per ~150ms at peak), 16 covers
    /// roughly two seconds of history, well above the dedup window.
    private var history: [DeltaRecord] = []
    private let maxHistorySize = 16

    /// Time window during which an identical (provider, role,
    /// normalized) delta is treated as a duplicate. 1.5s is long enough
    /// to catch reconnect-replays and short-segment rotations, short
    /// enough that the user genuinely re-saying "yes" twice still gets
    /// both occurrences appended.
    private let dedupWindowSeconds: TimeInterval = 1.5

    /// Diagnostic counters — useful for surfacing how often dedup
    /// actually fires in production.
    private(set) var acceptedCount: Int = 0
    private(set) var droppedCount: Int = 0

    /// Last delta that was rejected as a duplicate. Surfaced in
    /// diagnostics so we can audit dedup behavior without spamming
    /// every accept.
    private(set) var lastDroppedNormalized: String?

    // MARK: - Public API

    /// Returns `true` if the delta should be appended downstream; `false`
    /// if it's a duplicate that should be silently dropped. Recording
    /// happens as a side-effect of accept — callers should NOT call this
    /// to "preview" without acting on the result.
    func shouldAccept(_ text: String,
                      provider: RealtimeProviderID,
                      role: Role) -> Bool {
        // Pure-whitespace deltas carry no signal — drop those.
        // Punctuation-only deltas (",", ".", "?", "!") DO matter: they
        // drive `flushFinishedSentences` downstream, which is what
        // turns the streaming buffer into committed segments
        // incrementally. Filtering them as "empty after normalize"
        // (an earlier bug) meant terminators never reached the buffer,
        // sentences never flushed, and the whole translation stayed
        // invisible in `streaming` until the user pressed Stop —
        // observed in the wild as "Dropped duplicate output: ," in the
        // diagnostics log.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }

        let normalized = normalize(text)

        // Streaming providers (Groq Llama via SSE, OpenAI Realtime
        // session.output_transcript) emit chunks as short as a single
        // token. Token-level fragments like "you", " ist", " der"
        // legitimately recur across utterances — running our
        // (provider, role, normalized) dedup on them would suppress
        // perfectly valid content the moment two consecutive
        // utterances happen to share a function word. We therefore
        // skip the dedup check for short fragments and accept them
        // unconditionally. The 12-char threshold is well below typical
        // sentence-level emits (which are usually 30+ chars) but well
        // above per-token streaming chunks. Punctuation-only deltas
        // (whose `normalized` is empty after stripping punctuation
        // characters) also fall through this short-circuit, which is
        // exactly what we want — they carry sentence-boundary signal
        // for the streaming buffer.
        let minDedupLength = 12
        if normalized.count < minDedupLength {
            acceptedCount &+= 1
            return true
        }

        let now = Date()
        pruneExpired(now: now)

        let isDuplicate = history.contains { record in
            record.provider == provider &&
            record.role == role &&
            record.normalized == normalized
        }
        if isDuplicate {
            droppedCount &+= 1
            lastDroppedNormalized = normalized
            return false
        }

        // Accept: record + bound history size.
        history.append(DeltaRecord(
            normalized: normalized,
            provider: provider,
            role: role,
            timestamp: now
        ))
        if history.count > maxHistorySize {
            history.removeFirst()
        }
        acceptedCount &+= 1
        return true
    }

    /// Clear the entire history. Use on provider switch — we don't want
    /// service A's text to suppress an identical (but legitimate) emit
    /// from service B.
    func resetAll() {
        history.removeAll(keepingCapacity: true)
    }

    /// Clear history for one provider. Use on session refresh / drift
    /// recovery (we just told the service to start fresh, so its next
    /// emit may legitimately re-state context).
    func reset(provider: RealtimeProviderID) {
        history.removeAll { $0.provider == provider }
    }

    // MARK: - Internal

    private func pruneExpired(now: Date) {
        history.removeAll { now.timeIntervalSince($0.timestamp) > dedupWindowSeconds }
    }

    /// Normalize for dedup comparison: strip outer whitespace, strip
    /// trailing punctuation, lowercase. Matches the per-service dedup
    /// rule that's been working acceptably in IFlytek / Groq services,
    /// so service-internal state and TranscriptIngest stay aligned even
    /// if both fire briefly during a transition.
    private func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.trimmingCharacters(in: .punctuationCharacters)
        return stripped.lowercased()
    }
}
