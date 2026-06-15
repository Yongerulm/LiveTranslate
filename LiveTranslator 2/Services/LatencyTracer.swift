import Foundation
import Combine

/// Phase 9A — investigation harness for "transcript freezes
/// intermittently" complaints across both OpenAI Realtime and
/// iFLYTEK RTASR.
///
/// Each translation segment gets a `Trace` opened at audio-capture
/// time with a fresh UUID. As the segment flows through the
/// pipeline — VAD detected speech, WebSocket frame sent,
/// WebSocket server message received, MT request started, MT
/// response received, UI committed — we stamp a timestamp for
/// each stage. When the UI stamp arrives we emit ONE structured
/// log line summarising all per-stage deltas in milliseconds.
///
/// The log line is greppable from the diagnostic stream:
///
///     [trace 7F2A] route=AirPods cap→vad:120ms vad→ws:30ms
///     ws→srv:850ms srv→mt:5ms mt→ui:42ms total:1047ms
///
/// Comparing typical traces against frozen-stall traces tells us
/// EXACTLY which stage the pipeline is hung on (server response,
/// MT call, UI thread, etc.).
///
/// Traces older than `traceTTL` are purged on every emit so the
/// dictionary doesn't grow unbounded under high segment rates.
@MainActor
final class LatencyTracer: ObservableObject {

    static let shared = LatencyTracer()

    enum Stage: String, CaseIterable {
        case capture      // audio buffer captured + segment opened
        case vad          // VAD flipped to "speaking"
        case wsSent       // last audio frame for this segment sent to server
        case serverRecv   // server emitted any message back for this segment
        case mtStart      // chained MT (Hybrid path) fired
        case mtEnd        // chained MT completed
        case uiUpdate     // delegate hit the view model; UI re-rendered
    }

    struct Trace {
        let id: UUID
        var route: String?
        var stamps: [Stage: Date] = [:]
        let openedAt: Date = Date()
    }

    private var traces: [UUID: Trace] = [:]
    private let traceTTL: TimeInterval = 60

    // External hook so the diagnostic stream can surface the trace
    // lines through the existing app-wide log pipe. Wired in
    // TranslationViewModel.recordDiagnostic on init.
    var diagnosticEmit: ((String) -> Void)?

    /// Open a fresh trace at the start of a segment.
    func open(route: String?) -> UUID {
        let id = UUID()
        open(id: id, route: route)
        return id
    }

    /// Open a trace with a caller-provided UUID. Used when the
    /// segment ID is allocated on a background queue (e.g.
    /// `OpenAIRealtimeService.serialQueue`) so the caller can use
    /// the same identifier for `MeetingTranscriptStore`
    /// correlation AND for tracing without a race window.
    func open(id: UUID, route: String?) {
        purgeStale()
        var t = Trace(id: id)
        t.route = route
        t.stamps[.capture] = Date()
        traces[id] = t
    }

    /// Stamp a stage on an existing trace. No-op if the trace was
    /// already purged (long-running session, runaway segment).
    func stamp(_ id: UUID?, _ stage: Stage) {
        guard let id, var t = traces[id] else { return }
        // First write wins per stage so duplicate stamps from
        // retries don't reset the timeline.
        if t.stamps[stage] == nil {
            t.stamps[stage] = Date()
        }
        traces[id] = t
        // On UI commit emit the summary line and drop the trace.
        if stage == .uiUpdate {
            emitAndPurge(t)
        }
    }

    /// Manually expire a trace that never reached UI (errored,
    /// dropped). Useful for the parallel-MT path where one leg
    /// can succeed while the other fails.
    func abandon(_ id: UUID?, reason: String) {
        guard let id, let t = traces.removeValue(forKey: id) else { return }
        let alive = Date().timeIntervalSince(t.openedAt) * 1000
        diagnosticEmit?("[trace \(id.uuidString.prefix(4))] abandoned after \(Int(alive))ms — \(reason)")
    }

    // MARK: - Emission

    private func emitAndPurge(_ t: Trace) {
        let line = format(t)
        diagnosticEmit?(line)
        traces.removeValue(forKey: t.id)
    }

    private func format(_ t: Trace) -> String {
        let id = String(t.id.uuidString.prefix(4))
        let route = t.route ?? "?"
        var parts: [String] = ["[trace \(id)] route=\(route)"]

        // Build deltas walking the stage order so missing stages
        // just produce a "—" gap rather than a misleading 0.
        let order = Stage.allCases
        var lastStage: Stage? = nil
        for stage in order {
            guard let now = t.stamps[stage] else { continue }
            if let prev = lastStage, let prevAt = t.stamps[prev] {
                let ms = Int(now.timeIntervalSince(prevAt) * 1000)
                parts.append("\(prev.rawValue)→\(stage.rawValue):\(ms)ms")
            }
            lastStage = stage
        }
        if let first = t.stamps[.capture], let last = t.stamps[.uiUpdate] {
            let total = Int(last.timeIntervalSince(first) * 1000)
            parts.append("total:\(total)ms")
        }
        return parts.joined(separator: " ")
    }

    private func purgeStale() {
        let cutoff = Date().addingTimeInterval(-traceTTL)
        traces = traces.filter { $0.value.openedAt > cutoff }
    }
}
