import SwiftUI

/// Top-level entry point for the watchOS companion app.
///
/// Companion-app model (Variante A): the phone owns all translation
/// logic — audio capture, provider connections, TTS synthesis. The
/// watch is a thin client that:
///   * displays the latest transcript line (input + output)
///   * shows the active provider + connection state
///   * has a record-button that sends a toggle command to the phone
///
/// All state lives in `WatchPhoneSync`, which manages the WCSession
/// link to the iPhone. We hold a single instance via @StateObject so
/// the session persists across scene phase transitions.
///
/// Note on the type name: Xcode generated this file with
/// `LiveTranslator_Watch_AppApp` (autoderived from the bundle name)
/// — we keep the name so the project's auto-detected `@main` symbol
/// keeps resolving without us having to touch the build settings.
@main
struct LiveTranslator_Watch_AppApp: App {
    @StateObject private var sync = WatchPhoneSync.shared

    var body: some Scene {
        WindowGroup {
            WatchContentView(sync: sync)
        }
    }
}
