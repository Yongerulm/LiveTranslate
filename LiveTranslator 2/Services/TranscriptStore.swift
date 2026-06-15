import Foundation

/// Disk-backed persistence for completed conversation sessions.
///
/// All public read paths expose an `async` variant so callers from the main
/// actor never block the UI on disk I/O. Synchronous variants are kept only
/// for code paths that genuinely need them (background bootstrap).
final class TranscriptStore {
    static let shared = TranscriptStore()

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue = DispatchQueue(label: "com.speechkey.transcripts", qos: .utility)

    private init() {
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Async API (preferred)

    func loadSessions() async -> [ConversationSession] {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self = self else { continuation.resume(returning: []); return }
                continuation.resume(returning: self.loadSessionsUnlocked())
            }
        }
    }

    func saveSession(_ session: ConversationSession) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self = self else { continuation.resume(); return }
                var sessions = self.loadSessionsUnlocked()
                sessions.insert(session, at: 0)
                self.saveSessionsUnlocked(sessions)
                continuation.resume()
            }
        }
    }

    func deleteSession(id: UUID) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self = self else { continuation.resume(); return }
                let sessions = self.loadSessionsUnlocked().filter { $0.id != id }
                self.saveSessionsUnlocked(sessions)
                continuation.resume()
            }
        }
    }

    /// Replace a session in place — used by the AI summary cache so we can
    /// persist a generated summary onto the session without rewriting any
    /// other field.
    func updateSession(_ updated: ConversationSession) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self = self else { continuation.resume(); return }
                var sessions = self.loadSessionsUnlocked()
                if let index = sessions.firstIndex(where: { $0.id == updated.id }) {
                    sessions[index] = updated
                    self.saveSessionsUnlocked(sessions)
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Synchronous fallback (background bootstrap only)

    func loadSessionsSync() -> [ConversationSession] {
        queue.sync { loadSessionsUnlocked() }
    }

    private var storeURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeechKey", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("sessions.json")
    }

    private func loadSessionsUnlocked() -> [ConversationSession] {
        guard let data = try? Data(contentsOf: storeURL) else { return [] }
        return (try? decoder.decode([ConversationSession].self, from: data)) ?? []
    }

    private func saveSessionsUnlocked(_ sessions: [ConversationSession]) {
        guard let data = try? encoder.encode(sessions) else { return }
        Self.writeProtected(data, to: storeURL)
    }

    private static func writeProtected(_ data: Data, to url: URL) {
        try? data.write(to: url, options: .atomic)
        setFileProtectionIfPossible(url)
    }

    private static func setFileProtectionIfPossible(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

enum DiagnosticRedactor {
    static func redact(_ message: String) -> String {
        var result = message

        let patterns: [(String, String)] = [
            ("Bearer\\s+[A-Za-z0-9._\\-]+", "Bearer [REDACTED]"),
            ("api[_-]?key=\\\"[^\\\"]+\\\"", "api_key=\"[REDACTED]\""),
            ("api[_-]?secret=\\\"[^\\\"]+\\\"", "api_secret=\"[REDACTED]\""),
            ("signature=\\\"[^\\\"]+\\\"", "signature=\"[REDACTED]\""),
            ("key=([A-Za-z0-9._\\-]{12,})", "key=[REDACTED]"),
            ("sk-[A-Za-z0-9._\\-]+", "sk-[REDACTED]"),
            ("[A-Za-z0-9+/]{80,}={0,2}", "[REDACTED_LONG_TOKEN]")
        ]

        for (pattern, replacement) in patterns {
            result = result.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }

        return result
    }
}

struct DiagnosticEvent: Codable, Equatable {
    let timestamp: Date
    let sessionID: UUID
    let category: String
    let severity: String
    let message: String
    let thread: String
    let connectionState: String
    let quality: String
    let latencyMs: Int?
    let queuedAudioChunks: Int
    let droppedAudioChunks: Int
    let reconnectAttempts: Int
}

struct RealtimeSessionSnapshot: Codable, Equatable {
    let id: UUID
    let updatedAt: Date
    let startedAt: Date?
    let isRecording: Bool
    let inputLanguageDescription: String
    let outputLanguageCode: String
    let spokenInput: String
    let pinyinInput: String
    let translation: String
    let health: RealtimeConnectionHealth
}

/// Diagnostics persistence. Append is fire-and-forget; we hold an in-memory
/// ring buffer and flush it lazily to avoid hammering disk on every event.
final class DiagnosticsStore {
    static let shared = DiagnosticsStore()

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let queue = DispatchQueue(label: "com.speechkey.diagnostics", qos: .utility)
    private var maxEvents: Int { Constants.Diagnostics.maxEvents }

    /// Categories that are considered high-priority. When the ring buffer is
    /// full, low-priority entries get evicted first so we never lose a
    /// connect / disconnect / error / drift event to make room for a
    /// routine watchdog tick.
    private let highPriorityCategories: Set<String> = [
        "connection", "auth", "error", "drift", "lifecycle"
    ]
    private let highPrioritySeverities: Set<String> = ["warn", "error"]

    /// In-memory buffer, written to disk every `flushInterval` seconds or when
    /// `flush()` is called explicitly.
    private var inMemoryEvents: [DiagnosticEvent] = []
    private let flushInterval: TimeInterval = 5
    private var lastFlushAt = Date.distantPast

    private init() {
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // Restore previously persisted events so the debug report covers the
        // most recent app run too.
        queue.async { [weak self] in
            guard let self = self else { return }
            self.inMemoryEvents = self.loadEventsUnlocked()
        }
    }

    func append(
        category: String,
        severity: String = "info",
        sessionID: UUID = UUID(),
        message: String,
        connectionState: APIConnectionState,
        health: RealtimeConnectionHealth
    ) {
        let sanitizedMessage = DiagnosticRedactor.redact(message)
        let event = DiagnosticEvent(
            timestamp: Date(),
            sessionID: sessionID,
            category: category,
            severity: severity,
            message: sanitizedMessage,
            thread: Thread.isMainThread ? "main" : "background",
            connectionState: Self.describe(connectionState),
            quality: health.quality.rawValue,
            latencyMs: health.latencyMs,
            queuedAudioChunks: health.queuedAudioChunks,
            droppedAudioChunks: health.droppedAudioChunks,
            reconnectAttempts: health.reconnectAttempts
        )

        queue.async { [weak self] in
            guard let self = self else { return }
            self.inMemoryEvents.append(event)
            if self.inMemoryEvents.count > self.maxEvents {
                self.evictLowestPriorityEventsUnlocked(
                    overflow: self.inMemoryEvents.count - self.maxEvents
                )
            }
            self.flushIfNeededUnlocked()
        }
    }

    /// Prefer evicting routine low-priority events first (audio watchdog
    /// ticks, repetitive health updates). High-priority events
    /// (connect/disconnect, errors, drift) survive even under pressure.
    private func evictLowestPriorityEventsUnlocked(overflow: Int) {
        guard overflow > 0 else { return }
        var remainingToRemove = overflow

        // First pass: remove low-priority events from the oldest end.
        var index = 0
        while index < inMemoryEvents.count && remainingToRemove > 0 {
            let event = inMemoryEvents[index]
            let isHighPriority = highPriorityCategories.contains(event.category)
                || highPrioritySeverities.contains(event.severity)
            if !isHighPriority {
                inMemoryEvents.remove(at: index)
                remainingToRemove -= 1
            } else {
                index += 1
            }
        }

        // Second pass: if we still need to drop more, fall back to FIFO.
        if remainingToRemove > 0 {
            inMemoryEvents.removeFirst(min(remainingToRemove, inMemoryEvents.count))
        }
    }

    /// Drop all in-memory and on-disk diagnostic events. Used by the
    /// "Reset Debug Report" button so the user can run a fresh test and
    /// share a clean report without scrolling past old noise.
    func clearEvents() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.inMemoryEvents.removeAll(keepingCapacity: false)
            self.lastFlushAt = Date.distantPast
            try? FileManager.default.removeItem(at: self.eventsURL)
        }
    }

    /// Like `clearEvents` but also wipes the persisted session snapshot, so
    /// the next launch doesn't try to restore stale transcript text.
    func clearAll() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.inMemoryEvents.removeAll(keepingCapacity: false)
            self.lastFlushAt = Date.distantPast
            try? FileManager.default.removeItem(at: self.eventsURL)
            try? FileManager.default.removeItem(at: self.snapshotURL)
        }
    }

    func saveSnapshot(_ snapshot: RealtimeSessionSnapshot) {
        guard let data = try? encoder.encode(snapshot) else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.writeProtected(data, to: self.snapshotURL)
        }
    }

    func loadSnapshot() async -> RealtimeSessionSnapshot? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self = self else { continuation.resume(returning: nil); return }
                continuation.resume(returning: self.loadSnapshotUnlocked())
            }
        }
    }

    func loadSnapshotSync() -> RealtimeSessionSnapshot? {
        queue.sync { loadSnapshotUnlocked() }
    }

    func makeDebugReport(currentSnapshot: RealtimeSessionSnapshot?) -> String {
        queue.sync {
            let events = inMemoryEvents.suffix(120)
            let snapshot = currentSnapshot ?? loadSnapshotUnlocked()

            var lines: [String] = [
                "# SpeechKey Diagnostics",
                "",
                "Generated: \(Self.isoString(Date()))",
                ""
            ]

            if let snapshot {
                lines.append("## Session Snapshot")
                lines.append("- Updated: \(Self.isoString(snapshot.updatedAt))")
                lines.append("- Recording: \(snapshot.isRecording ? "yes" : "no")")
                lines.append("- Output language: \(snapshot.outputLanguageCode)")
                lines.append("- Quality: \(snapshot.health.quality.rawValue)")
                lines.append("- Latency: \(snapshot.health.latencyMs.map { "\($0) ms" } ?? "unknown")")
                lines.append("- Buffered audio chunks: \(snapshot.health.queuedAudioChunks)")
                lines.append("- Dropped audio chunks: \(snapshot.health.droppedAudioChunks)")
                lines.append("- Reconnect attempts: \(snapshot.health.reconnectAttempts)")
                lines.append("- Sent audio chunks: \(snapshot.health.sentAudioChunks)")
                lines.append("- Received output audio chunks: \(snapshot.health.receivedOutputAudioChunks)")
                lines.append("- Received transcript deltas: \(snapshot.health.receivedTranscriptDeltas)")
                lines.append("- Spoken chars: \(snapshot.spokenInput.count)")
                lines.append("- Translation chars: \(snapshot.translation.count)")
                lines.append("")
            }

            lines.append("## Recent Events")
            if events.isEmpty {
                lines.append("No diagnostic events recorded.")
            } else {
                for event in events {
                    lines.append("- \(Self.isoString(event.timestamp)) [\(event.severity.uppercased())/\(event.category)] \(DiagnosticRedactor.redact(event.message)) | session=\(event.sessionID.uuidString.prefix(8)), thread=\(event.thread), state=\(event.connectionState), quality=\(event.quality), latency=\(event.latencyMs.map { "\($0)ms" } ?? "n/a"), queue=\(event.queuedAudioChunks), dropped=\(event.droppedAudioChunks), reconnects=\(event.reconnectAttempts)")
                }
            }

            return lines.joined(separator: "\n")
        }
    }

    private var directoryURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeechKey", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private var eventsURL: URL {
        directoryURL.appendingPathComponent("diagnostic-events.json")
    }

    private var snapshotURL: URL {
        directoryURL.appendingPathComponent("realtime-session-snapshot.json")
    }

    private func flushIfNeededUnlocked() {
        let now = Date()
        guard now.timeIntervalSince(lastFlushAt) > flushInterval else { return }
        lastFlushAt = now
        guard let data = try? encoder.encode(inMemoryEvents) else { return }
        writeProtected(data, to: eventsURL)
    }

    private func loadEventsUnlocked() -> [DiagnosticEvent] {
        guard let data = try? Data(contentsOf: eventsURL) else { return [] }
        return (try? decoder.decode([DiagnosticEvent].self, from: data)) ?? []
    }

    private func loadSnapshotUnlocked() -> RealtimeSessionSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        return (try? decoder.decode(RealtimeSessionSnapshot.self, from: data))
    }

    private static func describe(_ state: APIConnectionState) -> String {
        switch state {
        case .idle:
            return "idle"
        case .connecting:
            return "connecting"
        case .connected:
            return "connected"
        case .reconnecting(let attempt):
            return "reconnecting(\(attempt))"
        case .disconnected:
            return "disconnected"
        case .invalidAPIKey:
            return "invalid_api_key"
        case .serverUnreachable:
            return "server_unreachable"
        case .error(let message):
            return "error(\(message))"
        }
    }

    private static func isoString(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private func writeProtected(_ data: Data, to url: URL) {
        try? data.write(to: url, options: .atomic)
        setFileProtectionIfPossible(url)
    }

    private func setFileProtectionIfPossible(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}
