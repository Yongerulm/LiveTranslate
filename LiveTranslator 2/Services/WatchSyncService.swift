import Foundation
import WatchConnectivity

/// Mediates between `TranslationViewModel` and the paired Apple Watch
/// companion app.
///
/// Two flows:
///   * **Phone → Watch (state):** snapshot of the current translation
///     state pushed via `updateApplicationContext`. Coalesced to ~4
///     pushes/sec max (Watch wake-up budget is precious) and deduped
///     against the previously sent payload. Survives the watch being
///     asleep — when the user raises their wrist next, the latest
///     context is already there.
///   * **Watch → Phone (commands):** user actions (toggle recording,
///     reconnect) arrive via `sendMessage`. Low-latency, requires
///     both apps to be reachable. The view model registers closures
///     for each command at startup; we just dispatch them on the
///     main actor.
///
/// Why this is a separate service rather than living inside
/// `TranslationViewModel`:
///   * The WCSession singleton has its own threading model (delegate
///     callbacks come in on a background queue). Isolating that
///     behind a clean `push(snapshot:)` / `onToggleRecording` API
///     keeps the view model free of WCSession-specific concurrency
///     boilerplate.
///   * Testing — the view model can be exercised with a fake sync
///     service that just records what was pushed.
///   * Tear-down — if we ever want to disable Watch sync entirely
///     (e.g. an explicit Settings toggle), it's one service to
///     short-circuit, not a sprinkle of guards throughout the VM.
@MainActor
final class WatchSyncService: NSObject {
    /// Singleton — `WCSession` itself is a singleton, so having more
    /// than one delegate object would just confuse the framework.
    static let shared = WatchSyncService()

    /// Closure the view model wires in at startup. Invoked on the
    /// main actor when the watch sends `toggleRecording`.
    var onToggleRecording: (() -> Void)?

    /// Closure for the watch's `reconnect` command. Wired the same
    /// way as `onToggleRecording`.
    var onReconnect: (() -> Void)?

    /// Whether `WCSession` reports a paired watch with the companion
    /// app installed. Read by the view model to decide whether
    /// pushing snapshots is even worth the CPU.
    private(set) var isWatchPaired: Bool = false

    /// Whether the watch app is currently reachable (foreground or
    /// recently-active background). Reachability is required for
    /// `sendMessage` — `updateApplicationContext` works either way.
    private(set) var isWatchReachable: Bool = false

    /// Diagnostic logger — wired by TranslationViewModel to forward
    /// into the diagnostic store. Without it the silent-skip paths
    /// (no watch paired, app not installed, etc.) disappear into
    /// NSLog and the user can only report "watch shows nothing".
    ///
    /// Messages logged BEFORE this is wired (e.g. `WCSession.activate`
    /// completing very fast, before the view model's init finished)
    /// get buffered in `pendingDiagnostics` and flushed as soon as
    /// the logger is set. So the diagnostic export never silently
    /// drops the first activation summary.
    var diagnosticLogger: ((String) -> Void)? {
        didSet {
            guard let diagnosticLogger else { return }
            for message in pendingDiagnostics {
                diagnosticLogger(message)
            }
            pendingDiagnostics.removeAll()
        }
    }

    /// Messages that arrived before `diagnosticLogger` was wired.
    /// Bounded to avoid unbounded growth if the logger is never set
    /// (shouldn't happen, but be defensive).
    private var pendingDiagnostics: [String] = []
    private let pendingDiagnosticsCap = 32

    /// Single point for logging — always goes to NSLog (visible in
    /// Xcode's device console) and, if the diagnostic logger is wired,
    /// also into the in-app diagnostic store. Buffering when the
    /// logger isn't set yet means we never lose the early activation
    /// summary.
    private func log(_ message: String) {
        NSLog("[SpeechKey/Watch] \(message)")
        if let diagnosticLogger {
            diagnosticLogger(message)
        } else if pendingDiagnostics.count < pendingDiagnosticsCap {
            pendingDiagnostics.append(message)
        }
    }

    /// Counter of `push(snapshot:)` calls that survived the activation
    /// + paired + installed guards. Surfaced via diagnostics so we
    /// can tell "I tried to push N times" from "I never tried because
    /// the gates were closed".
    private var pushCount: Int = 0

    /// Counter of pushes that were SKIPPED at the gate (activation
    /// pending, no watch paired, app not installed). Also surfaced
    /// in diagnostics — the ratio of skipped vs sent tells us
    /// instantly whether the watch is bootstrapped.
    private var skippedPushCount: Int = 0

    /// Last dictionary we successfully pushed. Used to dedupe
    /// identical payloads — sending the same context twice burns
    /// watch wake-up budget for nothing.
    private var lastPushedContext: [String: Any]?

    /// Debounce timer for `push(snapshot:)`. During a streaming
    /// translation the view model fires `recordingState` / transcript
    /// changes at ~12 Hz; pushing each one would saturate the channel.
    /// 250 ms gives ~4 updates/sec which is plenty for a glanceable
    /// watch display.
    private var pushTask: Task<Void, Never>?

    /// The next snapshot waiting to be pushed once the debounce
    /// timer fires. Replaced every time `push(snapshot:)` is called
    /// — only the most recent value wins.
    private var pendingSnapshot: WatchStateSnapshot?

    private override init() {
        super.init()
        guard WCSession.isSupported() else {
            log("init: WCSession NOT supported on this device — Watch sync disabled")
            return
        }
        log("init: WCSession supported, activating…")
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    // MARK: - Phone → Watch

    /// Queue a state snapshot for delivery to the watch. Coalesced
    /// to ~4 pushes/sec and deduped against the last successfully
    /// sent payload. Safe to call from any hot publishing path on
    /// the view model — repeated calls during a streaming
    /// translation collapse into a single push.
    func push(snapshot: WatchStateSnapshot) {
        guard WCSession.isSupported() else {
            logSkip(reason: "WCSession not supported on this device")
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated else {
            logSkip(reason: "session not activated (state=\(session.activationState.rawValue))")
            return
        }
        guard session.isPaired else {
            logSkip(reason: "no Apple Watch paired with this iPhone")
            return
        }
        guard session.isWatchAppInstalled else {
            logSkip(reason: "Watch companion app NOT installed — open the Watch app on iPhone → My Watch → install SpeechKey")
            return
        }

        pendingSnapshot = snapshot
        pushTask?.cancel()
        pushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self else { return }
            guard !Task.isCancelled else { return }
            guard let snapshot = self.pendingSnapshot else { return }
            self.pendingSnapshot = nil

            let payload = snapshot.toDictionary()
            if let last = self.lastPushedContext,
               NSDictionary(dictionary: last).isEqual(to: payload) {
                return // no-op — payload unchanged since last push
            }
            do {
                try WCSession.default.updateApplicationContext(payload)
                self.lastPushedContext = payload
                self.pushCount &+= 1
                // Log first few + every 10th — frequent enough to
                // confirm the connection is alive, sparse enough to
                // not flood the diagnostic store.
                if self.pushCount <= 3 || self.pushCount % 10 == 0 {
                    self.log("push #\(self.pushCount) sent (reachable=\(WCSession.default.isReachable))")
                }
            } catch {
                self.log("push failed: \(error.localizedDescription)")
            }
        }
    }

    /// Helper for the gate-skip paths above. Coalesces the same skip
    /// reason — we don't need 100 identical "Watch app not installed"
    /// lines when the user is typing rapidly.
    private func logSkip(reason: String) {
        skippedPushCount &+= 1
        // Section 7 (Phase 3) — log THROTTLE. Field reports show
        // 3800+ "push skipped" lines per session when the user
        // never installed the Watch companion — that's pure
        // diagnostic noise.
        //
        // New policy: emit the FIRST skip with the reason (so the
        // user knows what's wrong) and ONE SUMMARY line per
        // session at exponentially backed-off intervals (100,
        // 1000, 10000). Anything in between is silently
        // accumulated in the counter without logging.
        let shouldEmit = skippedPushCount == 1
                      || skippedPushCount == 100
                      || skippedPushCount == 1_000
                      || skippedPushCount == 10_000
        if shouldEmit {
            log("push skipped (\(skippedPushCount)×): \(reason)")
        }
    }
}

// MARK: - WCSessionDelegate

extension WatchSyncService: WCSessionDelegate {
    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let paired = session.isPaired
        let reachable = session.isReachable
        let installed = session.isWatchAppInstalled
        let errorDescription = error?.localizedDescription
        Task { @MainActor in
            self.isWatchPaired = paired
            self.isWatchReachable = reachable
            // Single-line summary of "where do we stand?" at startup.
            // Read this in the Diagnostics export to instantly
            // diagnose "watch shows nothing" complaints.
            let stateDescription: String = {
                switch activationState {
                case .notActivated:   return "notActivated"
                case .inactive:       return "inactive"
                case .activated:      return "activated"
                @unknown default:     return "unknown(\(activationState.rawValue))"
                }
            }()
            var summary = "WCSession activation: state=\(stateDescription) paired=\(paired) installed=\(installed) reachable=\(reachable)"
            if let err = errorDescription {
                summary += " error=\(err)"
            }
            self.log(summary)
        }
    }

    /// iOS-side requirement: when the user switches paired watches
    /// the session deactivates and we must re-activate so the new
    /// watch picks up our delegate.
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in
            WCSession.default.activate()
            // Drop our cached "last pushed" because the new watch
            // hasn't seen anything yet — first push to the new
            // device should always go through.
            self.lastPushedContext = nil
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isWatchReachable = reachable
        }
    }

    /// Commands from the watch arrive here. We use the `replyHandler`
    /// form so the watch knows whether the command was accepted —
    /// `sendMessage` without a reply handler is fire-and-forget which
    /// makes "did it actually toggle?" debugging painful.
    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String : Any],
                             replyHandler: @escaping ([String : Any]) -> Void) {
        let command = message[WatchCommand.key] as? String
        Task { @MainActor in
            switch command {
            case WatchCommand.toggleRecording:
                self.onToggleRecording?()
                replyHandler(["ok": true])
            case WatchCommand.reconnect:
                self.onReconnect?()
                replyHandler(["ok": true])
            default:
                replyHandler(["ok": false, "error": "unknown command: \(command ?? "<nil>")"])
            }
        }
    }

    /// Fire-and-forget messages also dispatch through the same
    /// switch. Watch clients SHOULD prefer the `replyHandler` form
    /// (handled above) but we support both for robustness.
    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String : Any]) {
        let command = message[WatchCommand.key] as? String
        Task { @MainActor in
            switch command {
            case WatchCommand.toggleRecording: self.onToggleRecording?()
            case WatchCommand.reconnect:       self.onReconnect?()
            default: break
            }
        }
    }
}
