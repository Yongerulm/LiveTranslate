import Foundation

/// Aufgabe 4B+ — Hybrid pipeline toggle state.
///
/// Encapsulates the single UserDefaults flag that decides whether
/// the iFLYTEK-based translation path uses `xftrans` (default,
/// iFLYTEK-only) or upgrades the MT layer to OpenAI's
/// `gpt-4o-mini`. The flag is independent of which `RealtimeProviderID`
/// is active — it only takes effect when the iFLYTEK service is
/// running AND the OpenAI key is present in the Keychain.
///
/// Separated out into its own tiny type so the upgrade path to a
/// future first-class `.iflytekHybrid` enum case is mechanical:
/// flip the consumers from `HybridModeSettings.useOpenAIMT` to
/// `activeProvider == .iflytekHybrid` and the call sites stay
/// identical.
enum HybridModeSettings {

    /// UserDefaults key — versioned so we can introduce a new
    /// migration later without colliding with stored values.
    private static let key = "iflytek.hybrid.useOpenAIMT_v1"
    private static let meetingProfileKey = "openai.meetingProfile.enabled_v1"

    /// Whether the iFLYTEK pipeline should route its MT layer
    /// through OpenAI gpt-4o-mini instead of xftrans. Off by
    /// default; switching on is the user's explicit opt-in.
    /// Legacy — still works for users who manually choose iFLYTEK
    /// as their provider, but the headline "Meeting Mode" preset
    /// no longer touches this flag (it now backs onto OpenAI
    /// Whisper directly).
    static var useOpenAIMT: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Whether the OpenAITranscribe (OpenAI Cheap) service should
    /// apply the Mandarin-business-tuned system prompt and STT
    /// language hint. Driven by selecting the `.hybrid` pipeline
    /// preset; cleared by selecting `.openAICheap` or any other.
    static var meetingProfileEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: meetingProfileKey) }
        set { UserDefaults.standard.set(newValue, forKey: meetingProfileKey) }
    }

    /// Phase 2 — when true, after each ZH→EN translation completes
    /// the iFLYTEK service kicks off a chained EN→DE call via the
    /// same gpt-4o-mini infrastructure. Populates the German
    /// column in the 3-column meeting view. Requires Hybrid Mode
    /// (`useOpenAIMT`) to be ON; without that flag there's no EN
    /// stream to chain off.
    private static let translateToGermanKey = "meeting.translateToGerman_v1"
    static var translateToGermanEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: translateToGermanKey) }
        set { UserDefaults.standard.set(newValue, forKey: translateToGermanKey) }
    }

    /// Phase 5A — master switch for the glossary feature. When
    /// off, the iFLYTEK Hybrid MT pipeline skips BOTH the prompt
    /// injection AND the deterministic post-MT correction pass.
    /// Default OFF because the prompt overhead (200-500 ms) hurts
    /// realtime feel; users who need terminology hardening for a
    /// specific meeting flip it on in Settings → Glossary.
    private static let glossaryKey = "meeting.glossaryEnabled_v1"
    static var glossaryEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: glossaryKey) }
        set { UserDefaults.standard.set(newValue, forKey: glossaryKey) }
    }

    /// Phase 5E — when true, the Hybrid MT pipeline routes through
    /// DeepSeek (api.deepseek.com) instead of OpenAI's
    /// chat.completions endpoint. DeepSeek is reachable from
    /// China without VPN — same Mandarin-business quality as
    /// gpt-4o-mini, often faster from APAC, and ZERO VPN
    /// configuration on the device.
    ///
    /// Requires a DeepSeek API key in the Keychain (`.deepSeek`
    /// slot). When the flag is on but the key is missing, the
    /// pipeline falls back to OpenAI gpt-4o-mini and surfaces a
    /// diagnostic.
    private static let useDeepSeekKey = "meeting.useDeepSeekForMT_v1"
    static var useDeepSeekForMT: Bool {
        get { UserDefaults.standard.bool(forKey: useDeepSeekKey) }
        set { UserDefaults.standard.set(newValue, forKey: useDeepSeekKey) }
    }

    /// Convenience — only meaningful to OFFER the toggle in
    /// Settings if both required credentials are present. The
    /// Settings UI hides the toggle entirely when this is false
    /// so users don't see an option that can't yet take effect.
    @MainActor
    static var isAvailable: Bool {
        let hasIFlytek = KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        let hasOpenAI  = KeychainHelper.shared.getAPIKey(for: .openAI) != nil
        return hasIFlytek && hasOpenAI
    }
}
