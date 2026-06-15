import SwiftUI

/// Modal setup sheet for a single provider. Combines the existing
/// `ProviderSetupGuide` content (how to get a key — steps + console
/// link) with the key-input fields, so the user has everything in one
/// place during first setup.
///
/// Layout:
///   * Scrollable upper area = setup guide (instructions, signup link)
///   * Pinned lower area = SecureField(s) + Save / Cancel
///
/// iFLYTEK is handled with three fields (AppID + APIKey + APISecret);
/// every other provider uses a single key. The "Save" button:
///   * Writes credentials to Keychain (via the view model so the
///     realtime service immediately picks up the new key)
///   * Bumps `keychainVersion` so the list / detail page re-renders
///   * Activates the provider if it isn't already active
///   * Dismisses the sheet
struct ProviderSetupSheet: View {

    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel
    @Binding var keychainVersion: Int
    @Binding var isPresented: Bool

    // Single-key state (used by every provider except iFLYTEK / MiniMax).
    @State private var keyDraft: String = ""
    // iFLYTEK three-field state.
    @State private var iflytekAppID: String = ""
    @State private var iflytekAPIKey: String = ""
    @State private var iflytekAPISecret: String = ""
    // MiniMax two-field state (Bearer key + Group ID).
    @State private var miniMaxAPIKey: String = ""
    @State private var miniMaxGroupID: String = ""

    @State private var hasExistingCredentials = false
    @State private var showRemoveConfirmation = false
    @State private var isShowingSavedFlash = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case singleKey
        case iflytekAppID
        case iflytekAPIKey
        case iflytekAPISecret
        case miniMaxAPIKey
        case miniMaxGroupID
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Setup-guide content sits at the top — the same
                    // content the legacy disclosure used to expand, just
                    // always-visible here since it's the point of the
                    // sheet.
                    ProviderSetupGuide(provider: provider)
                        .padding(.horizontal, 4)

                    Divider()
                        .padding(.vertical, 4)

                    keyEntrySection

                    if hasExistingCredentials {
                        removeButton
                    }

                    Spacer(minLength: 40)
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
            }
            .navigationTitle("Set up \(provider.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { isPresented = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveButtonLabel) { saveAndActivate() }
                        .bold()
                        .disabled(!canSave)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                }
            }
            .onAppear { refreshCredentialState() }
            .confirmationDialog(
                "Remove \(provider.displayName) credentials?",
                isPresented: $showRemoveConfirmation,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) { removeCredentials() }
                Button("Cancel", role: .cancel) {}
            }
            .overlay(alignment: .top) {
                if isShowingSavedFlash {
                    SavedFlashBanner()
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
    }

    // MARK: - Key entry

    @ViewBuilder
    private var keyEntrySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(hasExistingCredentials ? "Replace credentials" : "Enter your credentials")
                .font(.headline)

            // Qwen-only: region picker. DashScope API keys are bound
            // to the workspace's region, so the user has to tell us
            // which DC their key authenticates against.
            if provider == .qwen {
                qwenRegionPicker
            }

            switch provider {
            case .iflytek:
                iflytekFields
            case .miniMax:
                miniMaxFields
            default:
                singleKeyField
            }
        }
    }

    /// Region picker shown only for the Qwen provider. Surfaces the
    /// existing `viewModel.qwenRegion` so changes are persisted and
    /// pushed to the running service immediately (the service
    /// reconnects to the new DC on the next request).
    private var qwenRegionPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("DashScope Region")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)

            Picker("Region", selection: $viewModel.qwenRegion) {
                ForEach(QwenRegion.allCases) { region in
                    Text(region.displayName).tag(region)
                }
            }
            .pickerStyle(.segmented)

            Text(viewModel.qwenRegion.description)
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .padding(.bottom, 4)
    }

    private var singleKeyField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("API Key")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            SecureField("Paste your \(provider.displayName) key", text: $keyDraft)
                .focused($focusedField, equals: .singleKey)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.body.monospaced())
                .padding(12)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private var iflytekFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Order matches the iFLYTEK Global console (top-to-bottom:
            // APPID, then APISecret, then APIKey). Both 32-char hex
            // strings look identical, so matching the console order is
            // the single biggest mistake-preventer here — copy-pasting
            // straight down the console column then lands each value
            // in the right field.
            HStack(spacing: 6) {
                Image(systemName: "info.circle.fill")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                Text("Copy in the SAME order as the iFLYTEK console: AppID, then APISecret, then APIKey. The two 32-char values are easy to swap.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(Color.accentColor.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            credentialField(
                title: "AppID",
                placeholder: "e.g. ga9a81af (8 chars)",
                text: $iflytekAppID,
                field: .iflytekAppID,
                secure: false
            )
            credentialField(
                title: "APISecret",
                placeholder: "32-char hex (shown ABOVE APIKey in console)",
                text: $iflytekAPISecret,
                field: .iflytekAPISecret,
                secure: true
            )
            credentialField(
                title: "APIKey",
                placeholder: "32-char hex (shown BELOW APISecret in console)",
                text: $iflytekAPIKey,
                field: .iflytekAPIKey,
                secure: true
            )
        }
    }

    private var miniMaxFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Group ID is optional on the modern MiniMax dashboard —
            // newer accounts only see the API key and the server
            // derives attribution from the key itself. Older accounts
            // that still expose a Group ID can paste it into the
            // second field to be safe.
            HStack(spacing: 6) {
                Image(systemName: "info.circle.fill")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                Text("API Key is required — copy it from platform.minimax.io. Group ID is optional: only fill it in if your MiniMax dashboard exposes one. Newer accounts don't show a Group ID and the server resolves it from the API key automatically.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(Color.accentColor.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            credentialField(
                title: "API Key",
                placeholder: "Bearer token (long opaque string)",
                text: $miniMaxAPIKey,
                field: .miniMaxAPIKey,
                secure: true
            )
            credentialField(
                title: "Group ID (optional)",
                placeholder: "Leave blank if your dashboard doesn't show one",
                text: $miniMaxGroupID,
                field: .miniMaxGroupID,
                secure: false
            )
        }
    }

    @ViewBuilder
    private func credentialField(title: String,
                                 placeholder: String,
                                 text: Binding<String>,
                                 field: Field,
                                 secure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .focused($focusedField, equals: field)
            .textContentType(.password)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .font(.body.monospaced())
            .padding(12)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private var removeButton: some View {
        Button(role: .destructive) {
            showRemoveConfirmation = true
        } label: {
            Label("Remove stored credentials", systemImage: "trash")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .padding(.top, 8)
    }

    // MARK: - Save logic

    private var canSave: Bool {
        switch provider {
        case .iflytek:
            return !iflytekAppID.trimmed.isEmpty
                && !iflytekAPIKey.trimmed.isEmpty
                && !iflytekAPISecret.trimmed.isEmpty
        case .miniMax:
            // Only the API key is required. Group ID stays optional
            // because newer MiniMax accounts don't expose one — the
            // server resolves it from the key.
            return !miniMaxAPIKey.trimmed.isEmpty
        default:
            return !keyDraft.trimmed.isEmpty
        }
    }

    private var saveButtonLabel: String {
        hasExistingCredentials ? "Replace" : "Save & Activate"
    }

    private func saveAndActivate() {
        switch provider {
        case .iflytek:
            saveIFlytek()
        case .miniMax:
            saveMiniMax()
        default:
            saveSingleKey()
        }
        viewModel.refreshAPIKeyConfiguredStatus()
        keychainVersion &+= 1

        // Auto-activate if the user just configured a *new* provider.
        // Replacing credentials for an already-active provider doesn't
        // need re-activation — the existing service will pick up the
        // new key via configureProviderKey.
        //
        // Plugin-kind providers (voice engines like ElevenLabs/MiniMax,
        // MT engines like DeepSeek) are NOT primary translators —
        // they augment another pipeline rather than running one of
        // their own. Skip activation for them. The pipeline-specific
        // toggle (e.g. "Use DeepSeek instead of OpenAI" inside
        // iFLYTEK Backend) is the right place to opt a plugin into
        // the live MT path.
        let isPlugin = provider.kind == .voiceEngine || provider.kind == .mtEngine
        if !isPlugin,
           viewModel.activeProviderID != provider,
           canSave {
            viewModel.activeProviderID = provider
        }

        flashSavedAndDismiss()
    }

    private func saveSingleKey() {
        let trimmed = keyDraft.trimmed
        guard !trimmed.isEmpty else { return }

        // OpenAI and OpenAI Cheap share the same Keychain slot, so we
        // funnel both through `setAPIKey` (which also restarts the
        // realtime service) to keep them in sync.
        if provider == .openAI || provider == .openAITranscribe {
            viewModel.setAPIKey(trimmed)
        } else {
            KeychainHelper.shared.saveAPIKey(trimmed, for: provider)
            viewModel.configureProviderKey(trimmed, for: provider)
        }
    }

    private func saveIFlytek() {
        viewModel.configureIFlytekCredentials(
            appID: iflytekAppID.trimmed,
            apiKey: iflytekAPIKey.trimmed,
            apiSecret: iflytekAPISecret.trimmed
        )
    }

    private func saveMiniMax() {
        let trimmedGroup = miniMaxGroupID.trimmed
        viewModel.configureMiniMaxCredentials(
            apiKey: miniMaxAPIKey.trimmed,
            groupID: trimmedGroup.isEmpty ? nil : trimmedGroup
        )
    }

    private func removeCredentials() {
        viewModel.clearProviderKey(provider)
        viewModel.refreshAPIKeyConfiguredStatus()
        keychainVersion &+= 1
        keyDraft = ""
        iflytekAppID = ""
        iflytekAPIKey = ""
        iflytekAPISecret = ""
        miniMaxAPIKey = ""
        miniMaxGroupID = ""
        hasExistingCredentials = false
        // Don't auto-dismiss — user might want to immediately enter a
        // new key after removing the old one.
    }

    // MARK: - Helpers

    private func refreshCredentialState() {
        switch provider {
        case .iflytek:
            hasExistingCredentials = KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        case .miniMax:
            hasExistingCredentials = KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil
        default:
            hasExistingCredentials = KeychainHelper.shared.getAPIKey(for: provider) != nil
        }
    }

    private func flashSavedAndDismiss() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isShowingSavedFlash = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            withAnimation(.easeInOut(duration: 0.2)) {
                isShowingSavedFlash = false
                isPresented = false
            }
        }
    }
}

// MARK: - Saved flash banner

private struct SavedFlashBanner: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.white)
            Text("Saved")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.green)
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
    }
}

// MARK: - String trimming convenience

private extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
