import Foundation
import Combine

/// Phase 2 (Meeting Mode) — three-column transcript store.
///
/// The single-column `LiveTranscript` shipped with SpeechKey only
/// holds one stream of text — fine for the existing translate view
/// but insufficient for the meeting use case where the user wants
/// to see the source Chinese, the English translation, and the
/// German translation side-by-side.
///
/// This store owns three independent column states. Segments are
/// correlated across columns via a shared `UUID`: when IST emits
/// segment number `sn`, we mint a new UUID for it the first time
/// it appears and reuse the same UUID across the EN and DE columns
/// so the UI (Phase 3) can implement optional synchronized
/// scrolling.
///
/// Activation is independent of `RealtimeTranslationProvider`
/// identity — the view model populates the store whenever a
/// meeting-style preset is active. Outside meeting mode the store
/// stays empty and the existing single-column UI is unaffected.
///
/// Threading: `@MainActor` because all consumers are SwiftUI views
/// running on the main actor.
@MainActor
final class MeetingTranscriptStore: ObservableObject {

    // MARK: - Published state (read-only from outside)

    /// Finalized Chinese segments, in arrival order.
    @Published private(set) var zhSegments: [TranscriptSegment] = []

    /// Phase 5C — in-flight Chinese partial from IST's wpgs
    /// stream. Updated on every input-transcript delta and
    /// folded into `zhSegments` on final, so the ZH column shows
    /// recognition forming live instead of waiting for IST to
    /// commit a 2-5 s segment.
    @Published private(set) var zhStreaming: String = ""

    /// Finalized English segments, in arrival order. Populated by
    /// the existing ZH→EN gpt-4o-mini chain (the same one driving
    /// the legacy single-column UI).
    @Published private(set) var enSegments: [TranscriptSegment] = []

    /// In-flight English partial — the streaming buffer for whichever
    /// gpt-4o-mini SSE call is currently in progress. Reset when the
    /// final token of that segment arrives.
    @Published private(set) var enStreaming: String = ""

    /// Finalized German segments, in arrival order. Chained off the
    /// English stream — each EN final triggers an EN→DE gpt-4o-mini
    /// call (see `IFlytekRealtimeService.performChainedGermanTranslation`).
    @Published private(set) var deSegments: [TranscriptSegment] = []

    /// In-flight German partial.
    @Published private(set) var deStreaming: String = ""

    // MARK: - Internal correlation table

    /// `IST sn → shared UUID` map. The same UUID stamps the
    /// corresponding entries in all three column arrays.
    private var segIDByIST: [Int: UUID] = [:]

    // MARK: - Reading

    var isEmpty: Bool {
        zhSegments.isEmpty && zhStreaming.isEmpty &&
        enSegments.isEmpty && enStreaming.isEmpty &&
        deSegments.isEmpty && deStreaming.isEmpty
    }

    // MARK: - Segment correlation

    /// Return (and lazily create) the shared segment UUID for an
    /// IST segment number. The first call for a given `sn`
    /// allocates; subsequent calls return the cached value.
    func segmentUUID(forIST sn: Int) -> UUID {
        if let existing = segIDByIST[sn] { return existing }
        let new = UUID()
        segIDByIST[sn] = new
        return new
    }

    // MARK: - Append APIs

    /// Append a finalized Chinese segment. Called from the IST
    /// delegate path the moment IST emits a final result.
    /// Also clears the streaming buffer — the final supersedes
    /// whatever partial was last shown.
    func appendChineseSegment(text: String, segUUID: UUID) {
        zhStreaming = ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let segment = TranscriptSegment(id: segUUID, text: text, sourceLanguage: "zh")
        zhSegments.append(segment)
    }

    /// Phase 5C — overwrite the in-flight Chinese partial. IST's
    /// wpgs protocol sends the consolidated text on each delta
    /// (already collapsed across apd/rpl edits by the service),
    /// so we just replace — never append.
    func setChineseStreaming(_ text: String) {
        zhStreaming = text
    }

    /// Append a delta to the live English streaming buffer.
    /// Called for every gpt-4o-mini SSE token chunk during the
    /// ZH→EN translation of a segment.
    func appendEnglishDelta(_ delta: String) {
        enStreaming.append(delta)
    }

    /// Lock the current English streaming buffer into a finalized
    /// segment with the correlation UUID. Clears the buffer.
    /// No-op if the buffer is empty (e.g. translation produced no
    /// text — happens with iFLYTEK's filler segments like "嗯").
    func finalizeEnglishSegment(segUUID: UUID) {
        let text = enStreaming.trimmingCharacters(in: .whitespacesAndNewlines)
        enStreaming = ""
        guard !text.isEmpty else { return }
        let segment = TranscriptSegment(id: segUUID, text: text, sourceLanguage: "en")
        enSegments.append(segment)
    }

    /// Append a delta to the German streaming buffer.
    func appendGermanDelta(_ delta: String) {
        deStreaming.append(delta)
    }

    /// Lock the German streaming buffer.
    func finalizeGermanSegment(segUUID: UUID) {
        let text = deStreaming.trimmingCharacters(in: .whitespacesAndNewlines)
        deStreaming = ""
        guard !text.isEmpty else { return }
        let segment = TranscriptSegment(id: segUUID, text: text, sourceLanguage: "de")
        deSegments.append(segment)
    }

    // MARK: - Lifecycle

    /// Wipe all three columns + the correlation table. Called on
    /// session start, preset change, or explicit Clear.
    func reset() {
        zhSegments.removeAll()
        zhStreaming = ""
        enSegments.removeAll()
        enStreaming = ""
        deSegments.removeAll()
        deStreaming = ""
        segIDByIST.removeAll()
    }
}
