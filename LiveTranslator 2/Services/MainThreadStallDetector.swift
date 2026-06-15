import Foundation

/// Phase 9C — independent watchdog for main-thread stalls.
///
/// Fires from a background `DispatchSourceTimer` at fixed
/// intervals. On every fire it schedules a single sentinel block
/// on the main queue and notes the wall-clock time it scheduled
/// at; the sentinel records when it actually ran. The drift
/// between the two is "how long the main thread was busy or
/// blocked before it could service the sentinel".
///
/// Anything >50 ms while the user expects responsive translation
/// rendering is suspicious — SwiftUI re-renders, heavy regex,
/// blocking Keychain access, etc. The log line is greppable:
///
///     [main-stall] drift=120ms at 14:25:17.382
///
/// Designed to run for the entire app lifetime. Single shared
/// instance; idempotent start/stop so it survives scene-active
/// flapping.
final class MainThreadStallDetector {

    static let shared = MainThreadStallDetector()

    private let probeInterval: TimeInterval = 0.1
    private let stallThresholdSeconds: TimeInterval = 0.050
    private let queue = DispatchQueue(label: "com.speechkey.mainstall.probe",
                                     qos: .utility)
    private var timer: DispatchSourceTimer?
    private var isRunning = false

    /// External hook so the detector can route its log line through
    /// the existing diagnostic stream. Wired in TranslationViewModel.
    var diagnosticEmit: ((String) -> Void)?

    /// Total stalls observed since `start()`. Useful for the diag
    /// snapshot summary so we can see if stalls are accumulating.
    private(set) var observedStallCount: Int = 0

    private init() {}

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + self.probeInterval, repeating: self.probeInterval)
            t.setEventHandler { [weak self] in
                self?.probeOnce()
            }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            self.isRunning = false
        }
    }

    private func probeOnce() {
        let scheduledAt = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let ranAt = Date()
            let drift = ranAt.timeIntervalSince(scheduledAt)
            if drift > self.stallThresholdSeconds {
                self.observedStallCount += 1
                let ms = Int(drift * 1000)
                let ts = ISO8601DateFormatter().string(from: ranAt)
                self.diagnosticEmit?("[main-stall] drift=\(ms)ms at \(ts) (#\(self.observedStallCount))")
            }
        }
    }
}
