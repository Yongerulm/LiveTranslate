import Foundation
import Combine

/// Phase 7B — single source of truth for "which providers has the
/// user opted into".
///
/// Distinct from `KeychainHelper.hasKey(for:)`, which only tells us
/// whether credentials are stored. A provider can be:
///
///   * **enabled + has key** → fully active, appears in
///     Settings → AI Providers + counts as configured
///   * **enabled + no key** → user picked it during onboarding /
///     via the "+ Add provider" sheet but hasn't pasted a key yet;
///     row stays visible with a "needs setup" badge
///   * **disabled** → hidden from the AI Providers list entirely;
///     surfaces only inside the "+ Add provider" picker sheet
///
/// Persistence: `Set<RealtimeProviderID.rawValue>` JSON-encoded into
/// `UserDefaults`. Small set (≤ 9 strings), no need for anything
/// heavier.
///
/// Migration: on first launch after this store ships, we walk all
/// `RealtimeProviderID` cases and enable any provider whose
/// credentials are already in the Keychain. Existing users who
/// were happily configured before don't suddenly see an empty
/// providers list — their setup just becomes the new default.
@MainActor
final class UserEnabledProvidersStore: ObservableObject {

    static let shared = UserEnabledProvidersStore()

    /// Set of provider IDs the user has opted into.
    @Published private(set) var enabled: Set<RealtimeProviderID> = []

    private let storageKey = "providers.userEnabled.v1"
    private let migrationDoneKey = "providers.userEnabled.migrationDone.v1"

    // MARK: - Lifecycle

    private init() {
        load()
        runMigrationIfNeeded()
    }

    // MARK: - Queries

    func isEnabled(_ provider: RealtimeProviderID) -> Bool {
        enabled.contains(provider)
    }

    /// Filter helper for SettingsView. Replaces the bare
    /// `RealtimeProviderID.allCases.filter { $0.isVisibleInUI && ... }`
    /// pattern so visibility + user-pick stay in sync.
    func filterEnabled<C: Collection>(_ providers: C) -> [RealtimeProviderID]
    where C.Element == RealtimeProviderID {
        providers.filter { enabled.contains($0) }
    }

    // MARK: - Mutations

    /// Add a provider to the enabled set. Idempotent.
    func enable(_ provider: RealtimeProviderID) {
        guard !enabled.contains(provider) else { return }
        enabled.insert(provider)
        persist()
    }

    /// Add multiple at once (bulk enable from the onboarding
    /// multi-pick step). Single persist() call so we don't write
    /// UserDefaults N times.
    func enable(all providers: Set<RealtimeProviderID>) {
        let merged = enabled.union(providers)
        guard merged != enabled else { return }
        enabled = merged
        persist()
    }

    /// Remove a provider from the enabled set. Note: this does NOT
    /// wipe credentials — that's a separate explicit step in the
    /// UI (the destructive-style "Remove + delete key" action in
    /// the detail view). Disabling alone just hides the row.
    func disable(_ provider: RealtimeProviderID) {
        guard enabled.contains(provider) else { return }
        enabled.remove(provider)
        persist()
    }

    // MARK: - Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let rawValues = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        enabled = Set(rawValues.compactMap(RealtimeProviderID.init(rawValue:)))
    }

    private func persist() {
        let rawValues = enabled.map(\.rawValue).sorted()
        guard let data = try? JSONEncoder().encode(rawValues) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    // MARK: - Migration

    /// On first launch after this store ships, enable every
    /// provider that already has credentials in the Keychain.
    /// Without this, existing users would see an EMPTY AI Providers
    /// list after updating — even though all their keys are saved.
    private func runMigrationIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: migrationDoneKey) else { return }

        var discovered: Set<RealtimeProviderID> = []
        for provider in RealtimeProviderID.allCases {
            guard provider.isVisibleInUI else { continue }
            if hasCredentials(for: provider) {
                discovered.insert(provider)
            }
        }
        enabled.formUnion(discovered)
        persist()
        UserDefaults.standard.set(true, forKey: migrationDoneKey)
    }

    /// Match the credential-shape rules used in SettingsView's
    /// `providerHasCredentials`. Kept inline here to avoid a
    /// cross-module dependency on a SettingsView helper.
    private func hasCredentials(for provider: RealtimeProviderID) -> Bool {
        switch provider {
        case .iflytek:
            return KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        case .miniMax:
            return KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil
        case .openAI, .openAITranscribe, .anthropic:
            // OpenAI Realtime, OpenAI Cheap, and Anthropic share
            // the OpenAI Keychain slot (Anthropic's pipeline uses
            // OpenAI for STT + TTS). Any of them being enabled
            // implies a usable OpenAI key.
            return KeychainHelper.shared.getAPIKey(for: .openAI) != nil
        default:
            return KeychainHelper.shared.getAPIKey(for: provider) != nil
        }
    }
}
