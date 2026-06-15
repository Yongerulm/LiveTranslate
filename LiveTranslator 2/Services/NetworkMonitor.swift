import Combine
import Foundation
import Network

/// Observes connectivity using `NWPathMonitor`. We intentionally start the
/// published value as `nil` (wrapped as offline-equivalent for consumers) and
/// only switch to `.online` once we've received at least one path update —
/// this avoids the race where the app tries to open a websocket on cold launch
/// before the network stack has reported its true status.
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    /// Current network state. Defaults to `.offline` until the OS reports.
    let connectionStateSubject = CurrentValueSubject<NetworkConnectionState, Never>(.offline)

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.speechkey.network")
    private var hasReceivedFirstUpdate = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let state: NetworkConnectionState = path.status == .satisfied ? .online : .offline
            self.hasReceivedFirstUpdate = true
            // Only emit when state actually changes, to avoid spamming
            // subscribers on every WiFi router heartbeat.
            if self.connectionStateSubject.value != state {
                self.connectionStateSubject.send(state)
            }
        }
        monitor.start(queue: queue)
    }

    /// Light-weight reachability probe. Returns true if a short HEAD-ish
    /// request to OpenAI completes within the given timeout. Useful as a
    /// circuit-breaker before initiating the websocket on suspect networks
    /// (VPN routing satisfied but DNS broken, etc.). Failure here is *not* a
    /// hard error — we still try the websocket in case the probe was blocked
    /// but the realtime endpoint isn't.
    func probeReachability(timeout: TimeInterval = 4.0) async -> Bool {
        guard let url = URL(string: "https://api.openai.com/v1/models") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                // 401 (no auth) is fine — it means we reached the server.
                return (200...499).contains(http.statusCode)
            }
            return true
        } catch {
            return false
        }
    }
}
