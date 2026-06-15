import Foundation
import AVFoundation
import Combine
#if os(iOS)
import UIKit
#endif

/// Explicit state machine for the realtime translation session's
/// readiness. Owns the ORDERING of subsystem bring-up so we don't get
/// races where:
///
///   * `connectRealtimeServices()` is called twice in flight at once
///   * The websocket starts opening BEFORE the audio session is active,
///     so when audio finally starts the engine is in a weird state
///   * Foreground-comeback fires a connect while the prior background
///     teardown hasn't actually completed
///   * scene-phase callbacks interleave with network-online callbacks
///     in unpredictable orders
///
/// Why a coordinator instead of a flat property:
/// ---------------------------------------------
/// `apiConnectionState` is a downstream effect; it tells you what the
/// websocket thinks. It does NOT tell you whether the AVAudioSession
/// has been re-activated post-suspension, or whether the audio engine
/// has emitted its first buffer yet. Those are independent prerequisites
/// for the user to perceive the session as "ready". Treating them as
/// independent caused the foreground-recovery hang.
///
/// What this DOES NOT do (yet):
/// ----------------------------
/// We do not move the actual subsystem code into this file. The
/// coordinator only ORCHESTRATES — it holds the state, debounces
/// duplicate bootstraps, and exposes a single `bootstrap()` that view-
/// model code calls. The actual `audioService.startCapture()` and
/// `service.connect()` calls remain in the view model so this stays
/// small + reviewable.
///
/// Threading: pinned to `@MainActor` because it interacts with the
/// view model and SwiftUI state.
@MainActor
final class SessionLifecycleCoordinator {

    /// State machine. Transitions only ever advance (left-to-right) or
    /// reset to `.suspended` on a hard teardown (background expire,
    /// provider switch, explicit disconnect).
    enum State: String, Equatable {
        case suspended           // App was backgrounded or never started.
        case audioSessionReady   // AVAudioSession is active + configured.
        case engineReady         // AVAudioEngine is producing buffers.
        case serviceConnecting   // Realtime service WebSocket / HTTP setup in flight.
        case serviceReady        // Service is connected and accepting audio.
        case active              // Recording is live, end-to-end pipeline flowing.
    }

    private(set) var state: State = .suspended {
        didSet {
            guard oldValue != state else { return }
            stateSubject.send(state)
        }
    }

    /// Combine subject for observers (diagnostics, UI badges).
    let stateSubject = PassthroughSubject<State, Never>()

    /// In-flight bootstrap token. While non-nil, additional
    /// `bootstrap()` calls become no-ops (they trust the in-flight one
    /// to finish). Reset to nil on completion or failure.
    private var bootstrapTask: Task<Void, Never>?

    /// Last time we attempted a bootstrap. Used by the foreground-
    /// recovery path to avoid hammering connects when the user rapidly
    /// taps between Settings / Translate.
    private var lastBootstrapStartedAt: Date?

    /// Optional callback wiring — the view model installs these once
    /// at init. The coordinator never reaches "across" into the view
    /// model directly; it only invokes these closures.
    struct Hooks {
        /// Called when the coordinator decides we need to (re-)open
        /// the realtime service. Implementation should be idempotent
        /// — it may be called when already connected.
        let openService: @MainActor () -> Void
        /// Called when the coordinator detects the user just came
        /// back to foreground and an existing session is healthy
        /// enough to skip re-bootstrap. Implementation should refresh
        /// any UI state (clear stale "Reconnecting" badges, etc).
        let refreshUI: @MainActor () -> Void
        /// Called to record a diagnostic event for lifecycle
        /// transitions. Lets the view model funnel everything
        /// through its existing diagnostic store.
        let recordEvent: @MainActor (_ category: String, _ message: String) -> Void
    }

    private var hooks: Hooks?

    init() {}

    func install(hooks: Hooks) {
        self.hooks = hooks
    }

    // MARK: - Public API

    /// Re-run the readiness sequence from the current state forward.
    /// Idempotent: calling twice while a bootstrap is in flight is a
    /// no-op; calling when already `.active` is a no-op except for
    /// invoking `refreshUI`.
    func bootstrap(reason: String) {
        guard bootstrapTask == nil else {
            hooks?.recordEvent("lifecycle",
                               "Bootstrap requested (\(reason)) but one is already in flight — skipping")
            return
        }
        if state == .active {
            hooks?.recordEvent("lifecycle",
                               "Bootstrap requested (\(reason)) but session is already .active — refreshing UI only")
            hooks?.refreshUI()
            return
        }

        let startedAt = Date()
        lastBootstrapStartedAt = startedAt
        hooks?.recordEvent("lifecycle",
                           "Bootstrap starting (\(reason)) from state=\(state.rawValue)")

        bootstrapTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                self.bootstrapTask = nil
                self.hooks?.recordEvent(
                    "lifecycle",
                    "Bootstrap finished (\(reason)) → state=\(self.state.rawValue), elapsed=\(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s"
                )
            }

            // The actual ordering is delegated to the view model via
            // hooks. The coordinator just kicks the chain off and
            // tracks state transitions reported back via `transitionTo`.
            self.hooks?.openService()
        }
    }

    /// Hard teardown — caller has explicitly disconnected (provider
    /// switch, manual disconnect, background grace period elapsed).
    /// Next user activity will trigger a fresh bootstrap.
    func teardown(reason: String) {
        bootstrapTask?.cancel()
        bootstrapTask = nil
        state = .suspended
        hooks?.recordEvent("lifecycle", "Teardown (\(reason)) → state=suspended")
    }

    /// External reporters call this when their subsystem reaches a
    /// new ready state. Only advances forward — going from .serviceReady
    /// back to .audioSessionReady is a no-op (use `teardown` instead).
    func transitionTo(_ next: State, reason: String) {
        guard next.rank >= state.rank else {
            return
        }
        let old = state
        state = next
        hooks?.recordEvent(
            "lifecycle",
            "State \(old.rawValue) → \(next.rawValue) (\(reason))"
        )
    }

    /// Useful for the foreground-recovery code path: returns true if
    /// a recent bootstrap is fresh enough that we should skip kicking
    /// a new one (debounce).
    func isFreshBootstrap(within seconds: TimeInterval) -> Bool {
        guard let started = lastBootstrapStartedAt else { return false }
        return Date().timeIntervalSince(started) < seconds
    }
}

// MARK: - State ranking

private extension SessionLifecycleCoordinator.State {
    var rank: Int {
        switch self {
        case .suspended:         return 0
        case .audioSessionReady: return 1
        case .engineReady:       return 2
        case .serviceConnecting: return 3
        case .serviceReady:      return 4
        case .active:            return 5
        }
    }
}

// MARK: - Info.plist audit

/// Cheap static check that the app actually has the `audio` background
/// mode declared. If a user toggles "Continue in Background" but the
/// capability isn't set, the toggle becomes a placebo — we surface a
/// clear diagnostic event so the failure mode is debuggable.
enum BackgroundCapabilityAudit {

    /// True iff `UIBackgroundModes` in Info.plist contains `audio`.
    /// Without this, iOS suspends the app shortly after the
    /// `beginBackgroundTask` window expires, and the websocket dies.
    static var hasAudioBackgroundMode: Bool {
        guard let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] else {
            return false
        }
        return modes.contains("audio")
    }

    /// Human-readable summary suitable for surfacing in Settings or in
    /// diagnostics. Helpful when users report "Continue in Background
    /// doesn't work" — we can immediately see whether the build is
    /// even capable of it.
    static var summary: String {
        hasAudioBackgroundMode
            ? "Background audio: enabled in Info.plist"
            : "Background audio: NOT in Info.plist — 'Continue in Background' toggle will not work in this build"
    }
}
