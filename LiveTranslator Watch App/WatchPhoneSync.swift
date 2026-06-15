import Foundation
import Combine
import WatchConnectivity

/// Watch-side WCSession delegate. Mirrors `WatchSyncService` on the
/// phone — pulls state snapshots in via `didReceiveApplicationContext`
/// and sends user commands out via `sendMessage`.
///
/// Published state drives the SwiftUI view. We deliberately keep
/// these as separate fields (not one big snapshot value) so SwiftUI's
/// dependency tracking only re-renders the parts that actually
/// changed.
@MainActor
final class WatchPhoneSync: NSObject, ObservableObject {
    static let shared = WatchPhoneSync()

    // MARK: - Published mirror of phone state

    @Published private(set) var latestInputSegment:  String = ""
    @Published private(set) var latestOutputSegment: String = ""
    @Published private(set) var isRecording:         Bool   = false
    @Published private(set) var activeProviderName:  String = ""
    @Published private(set) var connectionStatus:    String = "Connecting…"
    @Published private(set) var connectionColorTag:  String = "neutral"

    /// `true` when WCSession reports the iPhone is reachable. The
    /// record button is disabled when false (and not already
    /// recording) — without reachability we couldn't deliver the
    /// command anyway, and showing a tap-able button that silently
    /// fails would be confusing.
    @Published private(set) var isPhoneReachable: Bool = false

    /// `true` once `WCSession.activate(...)` has completed. Drives
    /// the "Connecting to phone…" placeholder vs the real UI.
    @Published private(set) var hasActivated: Bool = false

    // MARK: - Lifecycle

    private override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    // MARK: - Watch → Phone commands

    /// Ask the phone to toggle its recording state. Fire-and-forget
    /// with a reply handler so we can surface "command rejected"
    /// errors (e.g. no API key configured on the phone) in a future
    /// version. For now we ignore the reply.
    func sendToggleRecording() {
        sendCommand(WatchCommand.toggleRecording)
    }

    /// Ask the phone to retry its realtime connection. Equivalent to
    /// tapping the "Reconnect" button in Settings → Network on the
    /// phone.
    func sendReconnect() {
        sendCommand(WatchCommand.reconnect)
    }

    private func sendCommand(_ command: String) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isReachable else { return }
        session.sendMessage(
            [WatchCommand.key: command],
            replyHandler: nil,
            errorHandler: { error in
                NSLog("[Watch] command '\(command)' failed: \(error.localizedDescription)")
            }
        )
    }

    // MARK: - Apply incoming state

    private func apply(snapshot: WatchStateSnapshot) {
        latestInputSegment  = snapshot.latestInputSegment
        latestOutputSegment = snapshot.latestOutputSegment
        isRecording         = snapshot.isRecording
        activeProviderName  = snapshot.activeProviderName
        connectionStatus    = snapshot.connectionStatus
        connectionColorTag  = snapshot.connectionColorTag
    }
}

// MARK: - WCSessionDelegate

extension WatchPhoneSync: WCSessionDelegate {
    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let reachable = session.isReachable
        // WCSession holds the most recent applicationContext from the
        // phone in `receivedApplicationContext` — we pick it up on
        // activation so the watch face is populated even if the
        // session activated while the phone is in the background and
        // can't push a new context.
        let initialContext = session.receivedApplicationContext
        Task { @MainActor in
            self.hasActivated = (activationState == .activated)
            self.isPhoneReachable = reachable
            if let snapshot = WatchStateSnapshot(dictionary: initialContext) {
                self.apply(snapshot: snapshot)
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isPhoneReachable = reachable
        }
    }

    /// Phone-pushed state arrives here. Decode via the shared
    /// snapshot bridge — if the payload is malformed (shouldn't
    /// happen in practice, but be defensive) we just ignore it
    /// rather than crash.
    nonisolated func session(_ session: WCSession,
                             didReceiveApplicationContext applicationContext: [String : Any]) {
        Task { @MainActor in
            guard let snapshot = WatchStateSnapshot(dictionary: applicationContext) else { return }
            self.apply(snapshot: snapshot)
        }
    }
}
