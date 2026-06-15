import Foundation
import Security

/// Stores per-provider credentials in the iOS Keychain.
///
/// The legacy account name `"openai-api-key"` is preserved so existing
/// installations keep working. New providers use the pattern
/// `"<provider-id>-api-key"` (e.g. `"gemini-api-key"`).
final class KeychainHelper {
    static let shared = KeychainHelper()
    private let service = "com.speechkey.app"
    private let legacyOpenAIAccount = "openai-api-key"

    private init() {}

    // MARK: - Legacy single-key API (OpenAI)

    func saveAPIKey(_ key: String) {
        saveAPIKey(key, for: .openAI)
    }

    func getAPIKey() -> String? {
        getAPIKey(for: .openAI)
    }

    func deleteAPIKey() {
        deleteAPIKey(for: .openAI)
    }

    // MARK: - Multi-provider API

    func saveAPIKey(_ key: String, for provider: RealtimeProviderID) {
        guard let data = key.data(using: .utf8) else { return }
        let account = accountName(for: provider)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }

    func getAPIKey(for provider: RealtimeProviderID) -> String? {
        let account = accountName(for: provider)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func deleteAPIKey(for provider: RealtimeProviderID) {
        let account = accountName(for: provider)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Returns whether each provider has a stored key. Used by the
    /// Settings UI to show a per-provider status indicator.
    func providersWithStoredKey() -> [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter { getAPIKey(for: $0) != nil }
    }

    private func accountName(for provider: RealtimeProviderID) -> String {
        // Preserve the historical account name for OpenAI so existing
        // installations don't lose their key on this upgrade.
        //
        // `.openAITranscribe` shares OpenAI's account — same platform.openai.com
        // key, just used against a different endpoint (`/v1/audio/transcriptions`
        // + `/v1/chat/completions` instead of the realtime websocket).
        // Re-using the slot means a user who already has OpenAI configured
        // can switch to the cheap pipeline without re-pasting their key,
        // and a key entered for either provider unlocks both.
        switch provider {
        case .openAI, .openAITranscribe: return legacyOpenAIAccount
        default:                         return "\(provider.rawValue)-api-key"
        }
    }

    // MARK: - iFLYTEK three-credential bundle
    //
    // iFLYTEK identifies a project by (AppID, APIKey, APISecret). The
    // existing single-key API stores `APIKey` in the legacy
    // "iflytek-api-key" slot (so `getAPIKey(for: .iflytek)` still works
    // for "has-key?" UI logic). The AppID and APISecret live in dedicated
    // keychain entries.
    //
    // We deliberately keep the three values in separate keychain items
    // (rather than a JSON blob) so that `getAPIKey(for:)` stays a single
    // string lookup and the existing Settings code that asks "does this
    // provider have a key?" keeps working without changes.

    private var iflytekAppIDAccount: String   { "iflytek-app-id" }
    private var iflytekSecretAccount: String  { "iflytek-api-secret" }

    func saveIFlytekCredentials(appID: String, apiKey: String, apiSecret: String) {
        saveString(appID,     accountName: iflytekAppIDAccount)
        saveAPIKey(apiKey, for: .iflytek)
        saveString(apiSecret, accountName: iflytekSecretAccount)
    }

    func getIFlytekAppID() -> String?     { loadString(accountName: iflytekAppIDAccount) }
    func getIFlytekAPIKey() -> String?    { getAPIKey(for: .iflytek) }
    func getIFlytekAPISecret() -> String? { loadString(accountName: iflytekSecretAccount) }

    /// Convenience used by `IFlytekRealtimeService.configure(...)`:
    /// returns nil if ANY of the three credentials is missing.
    func getIFlytekCredentialsBundle() -> (appID: String, apiKey: String, apiSecret: String)? {
        guard let appID = getIFlytekAppID(), !appID.isEmpty,
              let apiKey = getIFlytekAPIKey(), !apiKey.isEmpty,
              let secret = getIFlytekAPISecret(), !secret.isEmpty else {
            return nil
        }
        return (appID, apiKey, secret)
    }

    func deleteIFlytekCredentials() {
        deleteString(accountName: iflytekAppIDAccount)
        deleteAPIKey(for: .iflytek)
        deleteString(accountName: iflytekSecretAccount)
    }

    // MARK: - MiniMax credentials (API Key + optional Group ID)
    //
    // MiniMax accounts created before the 2026 dashboard redesign use
    // (API Key, Group ID); newer accounts only see an API key on
    // their platform page — the server now derives the Group ID
    // from the key itself. We model the API key as REQUIRED and the
    // Group ID as OPTIONAL: bundle getter returns nil if no API key
    // is stored, otherwise returns the API key plus whatever Group
    // ID slot contains (empty string when unset).
    //
    // Like iFLYTEK we keep the values in separate keychain entries
    // so the API-key slot stays usable through `getAPIKey(for:)`
    // (which all the "has key?" UI logic still calls).

    private var miniMaxGroupIDAccount: String { "minimax-group-id" }

    /// Save MiniMax credentials. `groupID` is optional — pass an
    /// empty string (or nil) when the user's MiniMax account doesn't
    /// expose a Group ID. Empty strings overwrite any previously
    /// stored value with an empty entry rather than deleting,
    /// keeping the keychain state explicit.
    func saveMiniMaxCredentials(apiKey: String, groupID: String?) {
        saveAPIKey(apiKey, for: .miniMax)
        saveString(groupID ?? "", accountName: miniMaxGroupIDAccount)
    }

    func getMiniMaxAPIKey() -> String?  { getAPIKey(for: .miniMax) }
    func getMiniMaxGroupID() -> String? { loadString(accountName: miniMaxGroupIDAccount) }

    /// Convenience used by `SpeechOutputService.configureMiniMax(...)`:
    /// returns nil only if the API key is missing or empty. `groupID`
    /// inside the tuple may be nil/empty for newer accounts where
    /// no Group ID is exposed.
    func getMiniMaxCredentialsBundle() -> (apiKey: String, groupID: String?)? {
        guard let apiKey = getMiniMaxAPIKey(), !apiKey.isEmpty else {
            return nil
        }
        let groupID = getMiniMaxGroupID()
        return (apiKey, groupID?.isEmpty == false ? groupID : nil)
    }

    func deleteMiniMaxCredentials() {
        deleteAPIKey(for: .miniMax)
        deleteString(accountName: miniMaxGroupIDAccount)
    }

    // MARK: - Generic string helpers

    private func saveString(_ value: String, accountName: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }

    private func loadString(accountName: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func deleteString(accountName: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName
        ]
        SecItemDelete(query as CFDictionary)
    }
}
