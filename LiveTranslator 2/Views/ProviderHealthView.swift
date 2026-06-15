import SwiftUI

/// Section 3 (Phase 3) — Provider Health Test screen.
///
/// Layout (top → bottom):
///   1. Provider info card — name, pipeline, models, key prefix.
///   2. Overall traffic-light banner — green / yellow / red.
///   3. Per-layer rows — Key / STT / MT / TTS / Network with
///      ✅ / ⚠️ / ❌ / ⋯ icons and a one-line reason underneath
///      each failing or warning layer.
///   4. Last error block — surfaces the most relevant error message
///      so the user can act on it (e.g. open the OpenAI billing
///      page when the failure is `insufficient_quota`).
///   5. Run / Re-run button — bottom-anchored CTA.
///
/// State is driven entirely by `Report?` — when nil we show the
/// pre-run empty state with a single Run button.
struct ProviderHealthView: View {
    @ObservedObject var viewModel: TranslationViewModel
    @State private var report: ProviderHealthTester.Report?
    @State private var isRunning: Bool = false
    @State private var metrics = ProviderHealthMetrics()

    /// The provider currently being tested. Defaults to the active
    /// one, but the user can switch in the picker at the top.
    @State private var selectedProvider: RealtimeProviderID = .openAI

    var body: some View {
        Form {
            providerPickerSection
            overallSection
            layersSection
            if let report, let action = remediationAction(for: report) {
                remediationSection(action: action)
            }
            runButtonSection
        }
        .navigationTitle("Provider Health")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
        .onAppear {
            // Default to whichever provider is currently active in
            // the translation view model — that's almost certainly
            // the one the user came here to debug.
            selectedProvider = viewModel.activeProviderID
        }
    }

    // MARK: - Sections

    private var providerPickerSection: some View {
        Section {
            Picker(selection: $selectedProvider) {
                ForEach(RealtimeProviderID.allCases.filter(\.isVisibleInUI)) { provider in
                    Text(provider.displayName).tag(provider)
                }
            } label: {
                Label("Provider", systemImage: "rectangle.stack")
            }
            .onChange(of: selectedProvider) { _, _ in
                // Show the persisted summary for the new pick so
                // the screen doesn't look unchanged when switching.
                report = nil
            }

            LabeledContent("Pipeline") {
                Text(selectedProvider.pipelineKindLabel)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Endpoint") {
                Text(selectedProvider.documentedEndpoint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .font(.caption.monospaced())
            }
            LabeledContent("API Key") {
                Text(ProviderHealthMetrics.keyPrefix(currentKey(for: selectedProvider)))
                    .foregroundStyle(.secondary)
                    .font(.caption.monospaced())
            }
        } header: {
            Text("Provider")
        } footer: {
            Text("Key prefix shows the first 5 and last 4 characters only. The full key never appears on this screen and is not exported in diagnostics.")
        }
    }

    @ViewBuilder
    private var overallSection: some View {
        Section {
            if let report {
                HStack(spacing: 12) {
                    Circle()
                        .fill(report.overall.color)
                        .frame(width: 14, height: 14)
                    Text(report.overall.headline(for: report.provider))
                        .font(.headline)
                    Spacer()
                    Text(formatRelative(report.lastTestedAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let lastTested = metrics.lastTested(provider: selectedProvider),
                      let lastOverall = metrics.lastOverall(provider: selectedProvider) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(lastOverall.color)
                        .frame(width: 14, height: 14)
                    Text("Last test: \(lastOverall.headline(for: selectedProvider))")
                        .font(.headline)
                    Spacer()
                    Text(formatRelative(lastTested))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Not tested yet — tap Run Health Test below.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Status")
        }
    }

    private var layersSection: some View {
        Section {
            layerRow(label: "API Key",     icon: "key.fill",
                     status: report?.key ?? .pending)
            layerRow(label: "STT",          icon: "waveform.badge.magnifyingglass",
                     status: report?.stt ?? .pending)
            layerRow(label: "MT",           icon: "character.bubble",
                     status: report?.mt ?? .pending)
            layerRow(label: "TTS",          icon: "speaker.wave.2",
                     status: report?.tts ?? .pending)
            layerRow(label: "Network",      icon: "network",
                     status: report?.network ?? .pending)
        } header: {
            Text("Layers")
        } footer: {
            Text("Each layer is tested with the smallest possible call: key validation hits /models, STT uploads 0.1 s of silent audio, MT requests a single-word completion. Total cost per run is fractions of a cent.")
        }
    }

    private func remediationSection(action: RemediationAction) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(action.title, systemImage: action.icon)
                    .font(.subheadline.weight(.semibold))
                Text(action.body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let url = action.url {
                    Link(destination: url) {
                        Label(action.linkLabel ?? "Open", systemImage: "arrow.up.right.square")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.top, 2)
                }
            }
        } header: {
            Text("Next Step")
        }
    }

    private var runButtonSection: some View {
        Section {
            Button {
                Task { await runTest() }
            } label: {
                HStack {
                    if isRunning {
                        ProgressView()
                        Text("Running…")
                    } else {
                        Image(systemName: "stethoscope")
                        Text(report == nil ? "Run Health Test" : "Re-run Health Test")
                    }
                    Spacer()
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
            }
            .disabled(isRunning)
        }
    }

    // MARK: - Layer row

    @ViewBuilder
    private func layerRow(label: String, icon: String, status: ProviderHealthTester.LayerStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .frame(width: 22)
                    .foregroundStyle(.secondary)
                Text(label)
                    .font(.subheadline.weight(.medium))
                Spacer()
                statusBadge(for: status)
            }
            if let detail = statusDetail(for: status) {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 34)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func statusBadge(for status: ProviderHealthTester.LayerStatus) -> some View {
        switch status {
        case .ok:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.green)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.orange)
        case .failed:
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(Color.red)
        case .notApplicable:
            Text("N/A")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        case .pending:
            if isRunning {
                ProgressView().scaleEffect(0.7)
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func statusDetail(for status: ProviderHealthTester.LayerStatus) -> String? {
        switch status {
        case .ok(let detail):           return detail
        case .warning(let reason):      return reason
        case let .failed(reason, _):    return reason
        case .notApplicable:            return "Not applicable for this provider."
        case .pending:                  return nil
        }
    }

    // MARK: - Run

    private func runTest() async {
        isRunning = true
        defer { isRunning = false }
        let credentials = credentialsForCurrentProvider()
        let result = await ProviderHealthTester.runHealthCheck(
            provider: selectedProvider,
            credentials: credentials,
            progress: { partial in
                // Stream partial reports back to the UI so layers
                // tick green one by one rather than all appearing
                // at once.
                Task { @MainActor in
                    self.report = partial
                }
            }
        )
        report = result
        metrics.record(result)
    }

    // MARK: - Credential helpers

    private func currentKey(for provider: RealtimeProviderID) -> String? {
        switch provider {
        case .openAI, .openAITranscribe:
            return KeychainHelper.shared.getAPIKey(for: .openAI)
        case .groq:
            return KeychainHelper.shared.getAPIKey(for: .groq)
        case .qwen:
            return KeychainHelper.shared.getAPIKey(for: .qwen)
        case .anthropic:
            return KeychainHelper.shared.getAPIKey(for: .anthropic)
        case .gemini:
            return KeychainHelper.shared.getAPIKey(for: .gemini)
        case .elevenLabs:
            return KeychainHelper.shared.getAPIKey(for: .elevenLabs)
        case .miniMax:
            return KeychainHelper.shared.getMiniMaxCredentialsBundle()?.apiKey
        case .iflytek:
            return KeychainHelper.shared.getIFlytekCredentialsBundle()?.apiKey
        case .deepSeek:
            return KeychainHelper.shared.getAPIKey(for: .deepSeek)
        }
    }

    private func credentialsForCurrentProvider() -> [String: String] {
        switch selectedProvider {
        case .openAI, .openAITranscribe, .groq, .qwen, .anthropic, .gemini, .elevenLabs, .deepSeek:
            return ["apiKey": currentKey(for: selectedProvider) ?? ""]
        case .miniMax:
            let bundle = KeychainHelper.shared.getMiniMaxCredentialsBundle()
            var dict: [String: String] = ["apiKey": bundle?.apiKey ?? ""]
            if let g = bundle?.groupID { dict["groupID"] = g }
            return dict
        case .iflytek:
            let bundle = KeychainHelper.shared.getIFlytekCredentialsBundle()
            return [
                "appID":     bundle?.appID ?? "",
                "apiKey":    bundle?.apiKey ?? "",
                "apiSecret": bundle?.apiSecret ?? ""
            ]
        }
    }

    // MARK: - Remediation routing

    private struct RemediationAction {
        let title: String
        let body: String
        let icon: String
        let linkLabel: String?
        let url: URL?
    }

    private func remediationAction(for report: ProviderHealthTester.Report) -> RemediationAction? {
        // Look at the worst failure and propose a concrete action.
        let failures: [ProviderHealthTester.LayerStatus] =
            [report.key, report.stt, report.mt, report.tts, report.network]
        for status in failures {
            if case let .failed(_, category) = status {
                switch category {
                case .insufficientQuota:
                    return RemediationAction(
                        title: "Top up provider credit",
                        body: "This key is valid, but the project has no usable quota for this model. Top up the project budget or switch to a key on a different funded project.",
                        icon: "creditcard",
                        linkLabel: "Open OpenAI Billing",
                        url: URL(string: "https://platform.openai.com/account/billing/overview")
                    )
                case .invalidAPIKey:
                    return RemediationAction(
                        title: "Update API key",
                        body: "The provider rejected this key. Copy the full key from the provider console — partial pastes are the most common cause.",
                        icon: "key",
                        linkLabel: nil,
                        url: nil
                    )
                case .modelNotAvailable:
                    return RemediationAction(
                        title: "Model not available on this key",
                        body: "This account doesn't have access to the model used by this pipeline. Check the project's allowed models or switch to a different provider in Settings.",
                        icon: "exclamationmark.triangle",
                        linkLabel: nil,
                        url: nil
                    )
                case .networkFailure:
                    return RemediationAction(
                        title: "Check network connection",
                        body: "Could not reach the provider's servers. Check Wi-Fi or cellular data, or try again on a different network if you're behind a VPN.",
                        icon: "wifi.exclamationmark",
                        linkLabel: nil,
                        url: nil
                    )
                default:
                    continue
                }
            }
        }
        return nil
    }

    // MARK: - Date formatting

    private func formatRelative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Local Extensions (overall colour + headline)

private extension ProviderHealthTester.Report.Overall {
    var color: Color {
        switch self {
        case .green:  return .green
        case .yellow: return .orange
        case .red:    return .red
        }
    }

    func headline(for provider: RealtimeProviderID) -> String {
        switch self {
        case .green:  return "\(provider.displayName) ready"
        case .yellow: return "\(provider.displayName) partially available"
        case .red:    return "\(provider.displayName) not usable"
        }
    }
}

private extension RealtimeProviderID {
    var pipelineKindLabel: String {
        switch self {
        case .openAI:           return "Realtime WebSocket (audio in / text + audio out)"
        case .openAITranscribe: return "Text pipeline (STT + MT + iOS TTS)"
        case .groq:             return "Text pipeline (Whisper + Llama + iOS TTS)"
        case .qwen:             return "Realtime WebSocket (DashScope)"
        case .anthropic:        return "Text streaming + OpenAI STT/TTS"
        case .iflytek:          return "Streaming STT + REST MT + iOS TTS"
        case .gemini:           return "Realtime Live API"
        case .miniMax:          return "MiniMax T2A v2 (TTS only)"
        case .elevenLabs:       return "ElevenLabs streaming (TTS only)"
        case .deepSeek:         return "DeepSeek chat (MT plugin · used inside iFLYTEK Hybrid)"
        }
    }
}
