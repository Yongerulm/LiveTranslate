import Foundation

/// Wire-format payload pushed from the iOS app to the paired Apple
/// Watch via `WCSession.updateApplicationContext`. Both targets read
/// this file (it sits in `Shared/` and is added to both targets'
/// Sources via Target Membership in Xcode).
///
/// Kept deliberately small: WCSession's applicationContext is
/// rate-limited and replaces the previous payload on every update,
/// so there's no value in cramming long transcript history into it.
/// The watch UI just shows the LATEST input + output line — anything
/// older lives on the phone where there's room for a real scrollable
/// transcript.
///
/// All fields are plist-serializable (`String` / `Bool`) so we can
/// round-trip through `[String: Any]` for the WCSession API without
/// any custom encoding.
struct WatchStateSnapshot: Equatable {
    /// Latest finalised source-language segment (what the user said).
    /// Empty before the first segment arrives.
    var latestInputSegment: String

    /// Latest finalised translated segment. Empty before the first
    /// translation arrives.
    var latestOutputSegment: String

    /// `true` while the phone is actively capturing audio. Drives
    /// the watch's record-button affordance (mic icon vs stop icon).
    var isRecording: Bool

    /// Display name of the active translation provider (e.g. "iFLYTEK
    /// Live", "Groq (Whisper + Llama)"). Shown as a small header on
    /// the watch so the user knows which engine is running.
    var activeProviderName: String

    /// Human-readable connection state, mirrors
    /// `TranslationViewModel.connectionStatusText`. Examples:
    /// "Connected", "Connecting", "Reconnecting 2", "Invalid API Key".
    var connectionStatus: String

    /// Semantic colour tag for the status dot — `Color` itself isn't
    /// plist-serializable so we pass a tag string and the watch
    /// resolves it to a SwiftUI `Color` locally. Values are kept in
    /// sync between phone (`makeColorTag`) and watch (`resolveColor`).
    /// One of: "ok", "warning", "error", "neutral".
    var connectionColorTag: String

    static let empty = WatchStateSnapshot(
        latestInputSegment: "",
        latestOutputSegment: "",
        isRecording: false,
        activeProviderName: "",
        connectionStatus: "Idle",
        connectionColorTag: "neutral"
    )

    // MARK: - Dictionary bridging

    /// Encode for `WCSession.updateApplicationContext`. WCSession
    /// expects `[String: Any]` with plist-compatible values; this
    /// helper is the single point where we cross the type boundary
    /// so the rest of the code stays type-safe.
    func toDictionary() -> [String: Any] {
        [
            Keys.latestInputSegment:  latestInputSegment,
            Keys.latestOutputSegment: latestOutputSegment,
            Keys.isRecording:         isRecording,
            Keys.activeProviderName:  activeProviderName,
            Keys.connectionStatus:    connectionStatus,
            Keys.connectionColorTag:  connectionColorTag
        ]
    }

    /// Decode from a `WCSession` payload. Returns nil only if the
    /// dictionary is completely missing the expected keys — partial
    /// payloads aren't possible because we always push the full
    /// struct.
    init?(dictionary: [String: Any]) {
        guard
            let latestInputSegment   = dictionary[Keys.latestInputSegment]  as? String,
            let latestOutputSegment  = dictionary[Keys.latestOutputSegment] as? String,
            let isRecording          = dictionary[Keys.isRecording]         as? Bool,
            let activeProviderName   = dictionary[Keys.activeProviderName]  as? String,
            let connectionStatus     = dictionary[Keys.connectionStatus]    as? String,
            let connectionColorTag   = dictionary[Keys.connectionColorTag]  as? String
        else { return nil }

        self.latestInputSegment  = latestInputSegment
        self.latestOutputSegment = latestOutputSegment
        self.isRecording         = isRecording
        self.activeProviderName  = activeProviderName
        self.connectionStatus    = connectionStatus
        self.connectionColorTag  = connectionColorTag
    }

    init(latestInputSegment: String,
         latestOutputSegment: String,
         isRecording: Bool,
         activeProviderName: String,
         connectionStatus: String,
         connectionColorTag: String) {
        self.latestInputSegment  = latestInputSegment
        self.latestOutputSegment = latestOutputSegment
        self.isRecording         = isRecording
        self.activeProviderName  = activeProviderName
        self.connectionStatus    = connectionStatus
        self.connectionColorTag  = connectionColorTag
    }

    // MARK: - Keys

    /// Dictionary keys — centralised so a typo in either target shows
    /// up at compile time on the symbol, not at runtime as a silently
    /// missing field.
    private enum Keys {
        static let latestInputSegment  = "latestInputSegment"
        static let latestOutputSegment = "latestOutputSegment"
        static let isRecording         = "isRecording"
        static let activeProviderName  = "activeProviderName"
        static let connectionStatus    = "connectionStatus"
        static let connectionColorTag  = "connectionColorTag"
    }
}

/// Wire-format payload for watch → phone commands. Sent via
/// `WCSession.sendMessage` (low-latency, requires both apps to be
/// reachable). Phone-side `WatchSyncService` dispatches each command
/// to the appropriate `TranslationViewModel` method.
///
/// All statics are `nonisolated` because the enum's default isolation
/// under Swift 6 strict concurrency is the main actor, but the
/// WCSession delegate methods (which read these constants) are
/// `nonisolated` — without the attribute the compiler errors with
/// "Main actor-isolated static property cannot be referenced from a
/// nonisolated context." Same pattern as MiniMaxTTSService's
/// `defaultModelID` / `baseURL`.
enum WatchCommand {
    nonisolated static let toggleRecording = "toggleRecording"
    nonisolated static let reconnect       = "reconnect"

    /// Dictionary key under which the command name is sent.
    nonisolated static let key = "command"
}
