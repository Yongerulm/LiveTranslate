import Foundation

/// iFLYTEK backend dispatch settings — IAT (legacy, single-utterance)
/// vs RTASR (continuous streaming).
///
/// IAT is iFLYTEK's classic ASR endpoint — robust but designed for
/// short utterances. SpeechKey hit the documented "invalid handle"
/// (code 10165) failure mode in continuous meeting use: after each
/// `vad_eos` trigger the server-side session becomes unusable and
/// every subsequent audio frame burns through a reconnect loop.
///
/// RTASR (`/v2/rtasr`) is the purpose-built continuous-streaming
/// endpoint. Same audio format, same credentials, different
/// transport.
///
/// Defaulting to RTASR on fresh installs and migrating existing
/// installs once. Users who hit a regional / billing issue with
/// RTASR can flip back to IAT from Settings → AI Providers →
/// iFLYTEK detail.
enum IFlytekBackendSettings {

    private static let useRTASRKey = "iflytek.backend.useRTASR_v1"
    private static let migratedKey = "iflytek.backend.useRTASR_v1.migrated"

    /// Whether the iFLYTEK pipeline should connect through RTASR
    /// instead of IAT. Default for fresh installs: ON.
    static var useRTASR: Bool {
        get {
            // First read: seed the default (ON) and remember we
            // did so. After that the stored value wins.
            if !UserDefaults.standard.bool(forKey: migratedKey) {
                UserDefaults.standard.set(true,  forKey: useRTASRKey)
                UserDefaults.standard.set(true,  forKey: migratedKey)
                return true
            }
            return UserDefaults.standard.bool(forKey: useRTASRKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: useRTASRKey)
            UserDefaults.standard.set(true,     forKey: migratedKey)
        }
    }

    /// Display label for the active backend — surfaced in
    /// diagnostics and (optionally) the header pipeline line.
    static var displayName: String {
        useRTASR ? "RTASR (continuous)" : "IAT (single-utterance)"
    }
}
