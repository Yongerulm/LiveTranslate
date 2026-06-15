import SwiftUI

/// Apple-Settings-style provider picker. Sits on its own page (pushed
/// from `SettingsView`) instead of as an inline expander section, so the
/// list stays scannable and only one provider's details are visible at
/// any time.
///
/// Each row is a NavigationLink into `ProviderDetailView` for that
/// provider. The trailing edge of each row shows one of three states:
///   * "Active" pill — this is the provider currently in use
///   * green "Key set" dot — has credentials, ready to activate
///   * grey "Not set up" label — needs the user to add a key
///
/// Tag chips under the provider name signal at a glance what each
/// provider is for ("Best quality", "Cheapest", "Best for Chinese",
/// etc.) — see `ProviderTag.swift` for the curated mapping.
struct ProviderListView: View {

    @ObservedObject var viewModel: TranslationViewModel
    /// Bumped by child views (the setup sheet, the key editor) so this
    /// list re-reads `KeychainHelper` for the "has key?" status. Keychain
    /// itself isn't observable, so we drive view invalidation manually
    /// the same way the legacy ProvidersSection did.
    @State private var keychainVersion: Int = 0

    var body: some View {
        List {
            Section {
                ForEach(visibleProviders) { provider in
                    NavigationLink {
                        ProviderDetailView(
                            provider: provider,
                            viewModel: viewModel,
                            keychainVersion: $keychainVersion
                        )
                    } label: {
                        ProviderListRow(
                            provider: provider,
                            isActive: viewModel.isProviderActive(provider),
                            hasCredentials: providerHasCredentials(provider),
                            activeReason: viewModel.activeReason(for: provider)
                        )
                    }
                }
            } header: {
                Text("Choose Provider")
            } footer: {
                Text("Tap a provider to see setup instructions and manage its API key. The active provider is used for all live translations.")
            }
        }
        .id(keychainVersion)   // force list rebuild when credentials change
        .navigationTitle("AI Providers")
        .navigationBarTitleDisplayMode(.large)
    }

    // MARK: - Helpers

    private var visibleProviders: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter { $0.isVisibleInUI }
    }

    /// iFLYTEK needs all three of AppID + APIKey + APISecret; everyone
    /// else just one. Same rule the legacy ProvidersSection used.
    private func providerHasCredentials(_ provider: RealtimeProviderID) -> Bool {
        if provider == .iflytek {
            return KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        }
        return KeychainHelper.shared.getAPIKey(for: provider) != nil
    }
}

// MARK: - Row

/// A single row in the provider list. Pure layout — no behaviour, since
/// the wrapping NavigationLink handles the tap.
///
/// Internal (not private) so SettingsView can render the same row inline
/// in its own provider section. Sharing the same row guarantees the
/// row visual stays in sync no matter where it's used.
struct ProviderListRow: View {
    let provider: RealtimeProviderID
    let isActive: Bool
    let hasCredentials: Bool
    /// Short caption shown next to the "ACTIVE" pill when the
    /// reason for the active state is non-obvious — e.g. OpenAI
    /// being lit up alongside iFLYTEK in Hybrid Mode. Renders as a
    /// small grey caption to the right of the badge. nil = no
    /// caption (the standard case for single-provider sessions).
    var activeReason: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            // Icon — colored only when this is the active provider, so
            // your eye lands on it without scanning labels.
            ZStack {
                Circle()
                    .fill(iconBackgroundColor.opacity(0.18))
                    .frame(width: 38, height: 38)
                Image(systemName: providerIconName(provider))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(iconBackgroundColor)
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(provider.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundColor(.primary)
                    if isVoiceEngine {
                        // Voice engines never "activate" as a
                        // translator — show their role explicitly so
                        // users don't expect the same flow.
                        Text("VOICE ENGINE")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple)
                            .clipShape(Capsule())
                    } else if isActive {
                        Text("ACTIVE")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green)
                            .clipShape(Capsule())
                        if let reason = activeReason {
                            Text(reason)
                                .font(.caption2.weight(.medium))
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Text(provider.shortRoleDescription)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if !provider.tags.isEmpty {
                    TagChipRow(tags: provider.tags)
                }

                if !isActive {
                    Text(statusLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(statusColor)
                        .padding(.top, 2)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var isVoiceEngine: Bool {
        provider.kind == .voiceEngine
    }

    private var iconBackgroundColor: Color {
        if isVoiceEngine { return .purple }
        if isActive { return .green }
        if hasCredentials { return .blue }
        return .gray
    }

    private var statusLabel: String {
        if isVoiceEngine {
            return hasCredentials
                ? "Voice engine ready · plugs into text-only providers"
                : "Not set up · tap to add ElevenLabs API key"
        }
        return hasCredentials ? "Ready · tap to activate" : "Not set up · tap to add API key"
    }

    private var statusColor: Color {
        if isVoiceEngine { return hasCredentials ? .purple : .secondary }
        return hasCredentials ? .blue : .secondary
    }
}

// MARK: - Tag chip row

/// Compact, wrapping row of `ProviderTag` chips. Uses HStack with
/// `Layout`-style wrapping fallback via fixedSize so it behaves on
/// narrow screens without needing a heavier custom Layout.
struct TagChipRow: View {
    let tags: [ProviderTag]

    var body: some View {
        // Use a horizontal flow. SwiftUI's iOS 16+ `Layout` would be
        // cleaner but adds maintenance burden; for ≤ 3 short tags an
        // HStack with `lineLimit(1)` is plenty.
        HStack(spacing: 6) {
            ForEach(tags) { tag in
                TagChip(tag: tag)
            }
        }
    }
}

private struct TagChip: View {
    let tag: ProviderTag

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: tag.iconName)
                .font(.system(size: 9, weight: .semibold))
            Text(tag.displayName)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundColor(tag.tintColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tag.tintColor.opacity(0.15))
        .clipShape(Capsule())
    }
}

// MARK: - Per-provider presentation helpers
//
// These live here (and in `ProviderDetailView`) rather than on
// `RealtimeProviderID` itself so the enum file stays purely about
// service identity. The mappings are UI concerns.

func providerIconName(_ provider: RealtimeProviderID) -> String {
    switch provider {
    case .openAI:           return "waveform.path.ecg"
    case .openAITranscribe: return "tag.fill"
    case .anthropic:        return "brain"
    case .gemini:           return "sparkles"
    case .iflytek:          return "globe.asia.australia.fill"
    case .groq:             return "bolt.fill"
    case .qwen:             return "waveform.and.person.filled"
    case .elevenLabs:       return "speaker.wave.3.fill"
    case .miniMax:          return "speaker.wave.2.bubble.left.fill"
    case .deepSeek:         return "bolt.horizontal.fill"
    }
}

extension RealtimeProviderID {
    /// One-line description used on the picker row. Kept short
    /// (≤ ~75 chars) so it doesn't wrap to a third line. Longer
    /// descriptions live in the detail view.
    var shortRoleDescription: String {
        switch self {
        case .openAI:           return "Premium realtime translation with natural voice."
        case .openAITranscribe: return "Same OpenAI key, ~60× cheaper. Uses iOS voice for output."
        case .anthropic:        return "Claude-powered text pipeline (not active yet)."
        case .gemini:           return "Google's realtime translation model."
        case .iflytek:          return "Asian-language specialist with a generous free tier."
        case .groq:             return "Sub-second latency with Whisper + Llama. Text-only output."
        case .qwen:             return "Alibaba Qwen3.5 realtime translation with voice cloning."
        case .elevenLabs:       return "Premium AI voices. Plugs into text-only providers as TTS."
        case .miniMax:          return "China-friendly AI voices. T2A v2 plugin for text-only providers."
        case .deepSeek:         return "China-accessible MT engine for iFLYTEK Hybrid. No VPN needed."
        }
    }
}
