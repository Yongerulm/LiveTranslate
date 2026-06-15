import SwiftUI
import AVKit
import Combine   // Timer.publish(...).autoconnect() for the ActiveAudioRouteRow refresh

struct SettingsView: View {
    @ObservedObject var viewModel: TranslationViewModel
    /// Owned at the SettingsView level (NOT inside a Section) because
    /// sheets presented from within Form sections are flaky — every
    /// re-render of the Section dismisses them. Top-level binding +
    /// `.sheet(item:)` is the only reliable presentation path.
    @State private var reportPayload: DebugReportPayload?

    /// Reactive subtitle for the Glossary row.
    @ObservedObject private var glossaryStore: GlossaryStore = .shared

    /// Friendly subtitle for the Glossary navigation row. We
    /// avoid singular/plural pluralization rules in code; "term"
    /// is correct for 1, "terms" for everything else.
    private var glossarySubtitle: String {
        let count = glossaryStore.entries.count
        return count == 1 ? "1 term" : "\(count) terms"
    }

    var body: some View {
        NavigationStack {
            Form {
                // Six top-level NavigationLinks. Each opens a focused
                // detail screen with the relevant sections, instead of
                // the previous "10 sections in one giant scroll".
                // Order matches user mental model: most-used at top.
                Section {
                    NavigationLink {
                        AIProvidersScreen(viewModel: viewModel)
                    } label: {
                        SettingsRow(icon: "cpu",
                                    title: "AI Providers",
                                    subtitle: viewModel.activeProviderState.displayName,
                                    accent: .blue)
                    }

                    NavigationLink {
                        GeneralScreen(viewModel: viewModel)
                    } label: {
                        SettingsRow(icon: "slider.horizontal.3",
                                    title: "General",
                                    subtitle: "Translation · Audio · Background",
                                    accent: .indigo)
                    }

                    NavigationLink {
                        TranscriptsScreen(viewModel: viewModel)
                    } label: {
                        SettingsRow(icon: "doc.text",
                                    title: "Transcripts & Summaries",
                                    subtitle: "AI summary · export",
                                    accent: .teal)
                    }

                    // Phase 4 — terminology layer. Injects user
                    // vocabulary into the OpenAI Hybrid MT prompts
                    // so names, company terms, and project
                    // codenames land consistently across ZH/EN/DE.
                    NavigationLink {
                        GlossaryView()
                    } label: {
                        SettingsRow(icon: "character.book.closed",
                                    title: "Glossary",
                                    subtitle: glossarySubtitle,
                                    accent: .pink)
                    }
                }

                Section {
                    NavigationLink {
                        NetworkScreen(viewModel: viewModel)
                    } label: {
                        SettingsRow(icon: "antenna.radiowaves.left.and.right",
                                    title: "Network",
                                    subtitle: viewModel.isChinaNetworkModeEnabled ? "China mode · on" : "Standard",
                                    accent: .orange)
                    }

                    NavigationLink {
                        UsageScreen(viewModel: viewModel)
                    } label: {
                        SettingsRow(icon: "chart.bar",
                                    title: "Usage & Costs",
                                    subtitle: viewModel.usageSubtitle,
                                    accent: .green)
                    }

                    NavigationLink {
                        DeveloperScreen(
                            viewModel: viewModel,
                            onShowReport: {
                                reportPayload = DebugReportPayload(text: viewModel.diagnosticsReportMarkdown)
                            }
                        )
                    } label: {
                        SettingsRow(icon: "hammer",
                                    title: "Diagnostics",
                                    subtitle: "Logs · provider health · debug report",
                                    accent: .gray)
                    }

                    NavigationLink {
                        AboutScreen()
                    } label: {
                        SettingsRow(icon: "info.circle",
                                    title: "About",
                                    subtitle: "Version · Privacy · Terms",
                                    accent: .purple)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .scrollContentBackground(.hidden)
            .background(Constants.Colors.background)
            .onAppear {
                viewModel.reloadUsageSummary()
                viewModel.refreshAudioOutputRoute()
            }
            // Sheet presented at the NavigationStack level — far above the
            // Form sections that previously dismissed it on re-render.
            .sheet(item: $reportPayload) { payload in
                DiagnosticReportSheet(reportText: payload.text)
            }
        }
    }
}

// MARK: - Settings row component
//
// Uniform row template for the top-level NavigationLinks. Icon +
// title + subtitle, color-coded accent. Keeps the root screen visually
// calm and scannable.
private struct SettingsRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let accent: Color

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(accent.opacity(0.22))
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.callout)
                    .foregroundColor(accent)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundColor(Constants.Colors.textPrimary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Detail screens

/// AI Providers — credentials, voices, modes, active-provider switch.
private struct AIProvidersScreen: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Form {
            PipelinePresetSection(viewModel: viewModel)
            ProvidersSection(viewModel: viewModel)
        }
        .navigationTitle("AI Providers")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
    }
}

/// Headline pipeline-preset chooser at the top of AI Providers.
/// Treat translation pipelines as the user-facing primary
/// abstraction — one row per curated pipeline, the active one is
/// visibly selected, and "More pipelines…" hosts the long-tail
/// providers (Groq, Qwen) behind a disclosure so the main screen
/// stays focused.
private struct PipelinePresetSection: View {
    @ObservedObject var viewModel: TranslationViewModel
    @State private var showingMore = false

    var body: some View {
        Section {
            ForEach(PipelinePreset.allCases.filter(\.isHeadline)) { preset in
                PipelinePresetRow(
                    preset: preset,
                    isSelected: viewModel.currentPipelinePreset == preset,
                    isReady: presetIsReady(preset),
                    onTap: { viewModel.selectPipelinePreset(preset) }
                )
            }
            DisclosureGroup(isExpanded: $showingMore) {
                ForEach(PipelinePreset.allCases.filter { !$0.isHeadline }) { preset in
                    PipelinePresetRow(
                        preset: preset,
                        isSelected: viewModel.currentPipelinePreset == preset,
                        isReady: presetIsReady(preset),
                        onTap: { viewModel.selectPipelinePreset(preset) }
                    )
                }
            } label: {
                Label("More pipelines", systemImage: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Translation Pipeline")
        } footer: {
            Text("Tap a pipeline to use it. Hybrid combines iFLYTEK's Chinese ASR with OpenAI's English translation — strongly recommended for business and technical Chinese meetings.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Whether every credential a preset needs is actually
    /// configured. Rows for incomplete presets get a "Needs setup"
    /// label so the user sees why tapping doesn't immediately work.
    private func presetIsReady(_ preset: PipelinePreset) -> Bool {
        preset.requiredProviders.allSatisfy { provider in
            providerHasCredentials(provider)
        }
    }

    private func providerHasCredentials(_ provider: RealtimeProviderID) -> Bool {
        switch provider {
        case .openAI, .openAITranscribe, .anthropic:
            return KeychainHelper.shared.getAPIKey(for: .openAI) != nil
        case .groq:
            return KeychainHelper.shared.getAPIKey(for: .groq) != nil
        case .qwen:
            return KeychainHelper.shared.getAPIKey(for: .qwen) != nil
        case .iflytek:
            return KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        case .gemini:
            return KeychainHelper.shared.getAPIKey(for: .gemini) != nil
        case .elevenLabs:
            return KeychainHelper.shared.getAPIKey(for: .elevenLabs) != nil
        case .miniMax:
            return KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil
        case .deepSeek:
            return KeychainHelper.shared.getAPIKey(for: .deepSeek) != nil
        }
    }
}

/// One row in the pipeline-preset picker. Tappable; active preset
/// gets a filled accent background + checkmark trailing.
private struct PipelinePresetRow: View {
    let preset: PipelinePreset
    let isSelected: Bool
    let isReady: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    Circle()
                        .fill(preset.accentColor.opacity(isSelected ? 0.28 : 0.18))
                        .frame(width: 40, height: 40)
                    Image(systemName: preset.iconName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(preset.accentColor)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(preset.displayName)
                            .font(.body.weight(.semibold))
                            .foregroundColor(.primary)
                        Text(preset.costTier.label)
                            .font(.caption.weight(.bold))
                            .foregroundColor(preset.costTier.color)
                        Spacer()
                        if isSelected {
                            Text("ACTIVE")
                                .font(.caption2.weight(.bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green)
                                .clipShape(Capsule())
                        } else if !isReady {
                            Text("NEEDS SETUP")
                                .font(.caption2.weight(.bold))
                                .foregroundColor(.orange)
                        }
                    }
                    Text(preset.bestFor)
                        .font(.caption.weight(.medium))
                        .foregroundColor(.secondary)
                    if isSelected {
                        Text(preset.subtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }
}

/// General — translation languages, audio behavior, background.
/// Combines what used to be 4 separate top-level sections.
private struct GeneralScreen: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Form {
            AppearanceSection(viewModel: viewModel)
            TranslationSection(viewModel: viewModel)
            LiveDisplaySection(viewModel: viewModel)
            AudioLatencySection(viewModel: viewModel)
            HeadphonesSection(viewModel: viewModel)
            BackgroundSection(viewModel: viewModel)
        }
        .navigationTitle("General")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
    }
}

/// Appearance — color scheme override (Light / Dark / System). Sits
/// at the very top of the General screen because it changes the
/// look of every screen below it — most users will reach for it
/// once, then never again.
private struct AppearanceSection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Section {
            Picker(selection: $viewModel.colorSchemePreference) {
                ForEach(ColorSchemePreference.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            } label: {
                Label("Theme", systemImage: "circle.lefthalf.filled")
            }
            .pickerStyle(.menu)
        } header: {
            Text("Appearance")
        } footer: {
            Text("System follows your iPhone's Display & Brightness setting. Light and Dark pin SpeechKey regardless of the system.")
        }
    }
}

/// Transcripts & AI summaries. Future home for session export +
/// transcript privacy controls.
private struct TranscriptsScreen: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Form {
            AISummarySection(viewModel: viewModel)
        }
        .navigationTitle("Transcripts & Summaries")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
    }
}

/// Network & connectivity — China mode, retry behavior, resilience.
private struct NetworkScreen: View {
    @ObservedObject var viewModel: TranslationViewModel
    @State private var reportPayload: DebugReportPayload?

    var body: some View {
        Form {
            // Section 3 (Phase 3) — direct entry into the layer-by-layer
            // Provider Health Test. Lives in Network because users
            // come here when "the connection feels broken" — which is
            // exactly the umbrella the Health screen covers.
            Section {
                NavigationLink {
                    ProviderHealthView(viewModel: viewModel)
                } label: {
                    Label("Provider Health Test", systemImage: "stethoscope")
                }
            } footer: {
                Text("Per-layer status (Key / STT / MT / TTS / Network) for the active provider. Tells you exactly which layer is failing instead of a generic error.")
            }
            ConnectionSection(viewModel: viewModel)
            ResilienceSection(
                viewModel: viewModel,
                onShowReport: {
                    reportPayload = DebugReportPayload(text: viewModel.diagnosticsReportMarkdown)
                }
            )
        }
        .navigationTitle("Network")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
        .sheet(item: $reportPayload) { payload in
            DiagnosticReportSheet(reportText: payload.text)
        }
    }
}

/// Usage and cost tracking.
private struct UsageScreen: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Form {
            UsageSection(viewModel: viewModel)
        }
        .navigationTitle("Usage & Costs")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
        .onAppear { viewModel.reloadUsageSummary() }
    }
}

/// Developer / Diagnostics — runtime state, debug report, advanced.
private struct DeveloperScreen: View {
    @ObservedObject var viewModel: TranslationViewModel
    let onShowReport: () -> Void

    var body: some View {
        Form {
            RuntimeSection(viewModel: viewModel)
            OnboardingDebugSection()
            ResilienceSection(
                viewModel: viewModel,
                onShowReport: onShowReport
            )
        }
        .navigationTitle("Developer")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
    }
}

// MARK: - Sections

/// Each section is extracted so SwiftUI can invalidate them independently.
/// In the old monolithic Settings form, any @Published change on the view
/// model (including every audio level update at 12 Hz) re-evaluated the entire
/// Form body. Now only the sections that actually depend on the changed
/// properties re-evaluate.
private struct ConnectionSection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Section("Connection") {
            // Use the live active-provider display name instead of a
            // hardcoded "OpenAI". The label is reflective state, not a
            // static heading — the user picks a different provider in
            // AI Providers and expects to see THAT name in the status
            // row. The earlier hardcoded literal made the row lie about
            // what was actually connected (e.g. showing "OpenAI →
            // Connected" while iFLYTEK was the live socket).
            LabeledContent(viewModel.activeProviderID.displayName) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.connectionStatusColor)
                        .frame(width: 8, height: 8)

                    Text(viewModel.connectionStatusText)
                        .foregroundColor(viewModel.connectionStatusColor)
                }
            }

            Button {
                viewModel.retryConnection()
            } label: {
                Label("Reconnect", systemImage: "arrow.clockwise")
            }
        }
    }
}

/// Wraps the report text so we can use `.sheet(item:)` — passing an
/// Identifiable payload avoids the classic SwiftUI race where setting
/// `reportText` and `showReportSheet = true` in the same tick causes the
/// first sheet presentation to dismiss itself immediately.
private struct DebugReportPayload: Identifiable {
    let id = UUID()
    let text: String
}

private struct ResilienceSection: View {
    @ObservedObject var viewModel: TranslationViewModel
    let onShowReport: () -> Void
    @State private var showResetConfirmation = false

    var body: some View {
        Section {
            Toggle(isOn: $viewModel.isChinaNetworkModeEnabled) {
                Label("China Network Mode", systemImage: "network")
            }

            LabeledContent("Quality", value: viewModel.connectionHealth.quality.rawValue)
            LabeledContent("Buffered audio", value: "\(viewModel.connectionHealth.queuedAudioChunks)")
            LabeledContent("Dropped chunks", value: "\(viewModel.connectionHealth.droppedAudioChunks)")
            LabeledContent("Sent audio", value: "\(viewModel.connectionHealth.sentAudioChunks)")
            LabeledContent("Output audio", value: "\(viewModel.connectionHealth.receivedOutputAudioChunks)")
            LabeledContent("Text deltas", value: "\(viewModel.connectionHealth.receivedTranscriptDeltas)")

            if let latency = viewModel.connectionHealth.latencyMs {
                LabeledContent("Latency", value: "\(latency) ms")
            }

            Button {
                // Defer to the SettingsView-level sheet. Presenting the
                // sheet from within a Form Section is unreliable on iOS —
                // the Section's re-render dismisses the sheet on the
                // first attempt.
                onShowReport()
            } label: {
                Label("Show Debug Report", systemImage: "doc.text.magnifyingglass")
            }

            Button(role: .destructive) {
                showResetConfirmation = true
            } label: {
                Label("Reset Debug Report", systemImage: "trash")
            }

            Toggle(isOn: $viewModel.isDebugOverlayEnabled) {
                Label("Debug Overlay", systemImage: "speedometer")
            }
        } header: {
            Text("Realtime Resilience")
        } footer: {
            Text("China Network Mode uses longer tolerance windows, jittered reconnects, application-level keep-alives, and local audio buffering for unstable VPN connections. Reset Debug Report wipes the local diagnostic events so the next share is a clean repro.")
        }
        .confirmationDialog(
            "Reset diagnostic report?",
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset", role: .destructive) {
                viewModel.resetDiagnosticsReport()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes all stored diagnostic events. The next debug report will start from scratch.")
        }
    }
}

// MARK: - Diagnostic report sheet

/// A scrollable view over the full report text with two robust ways to
/// extract it: copy-to-clipboard (always works) and a UIKit-backed share
/// sheet (works even when SwiftUI's `ShareLink` is misbehaving).
private struct DiagnosticReportSheet: View {
    let reportText: String
    @Environment(\.dismiss) private var dismiss
    @State private var didCopy = false
    @State private var showShareSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(reportText.isEmpty ? "No diagnostic events recorded yet." : reportText)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundColor(Constants.Colors.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Constants.Layout.padding)
            }
            .background(Constants.Colors.background.ignoresSafeArea())
            .navigationTitle("Debug Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            UIPasteboard.general.string = reportText
                            didCopy = true
                        } label: {
                            Label(didCopy ? "Copied!" : "Copy to Clipboard", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                        }

                        Button {
                            showShareSheet = true
                        } label: {
                            Label("Share…", systemImage: "square.and.arrow.up")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showShareSheet) {
                ActivityShareSheet(items: [reportText])
            }
        }
    }
}

/// UIKit-backed share sheet. SwiftUI's `ShareLink` has known issues where
/// it does nothing on iPad / certain iOS builds when the item is a long
/// computed string. `UIActivityViewController` is the reliable fallback.
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// APIKeySection removed — each provider row in ProvidersSection now hosts
// its own SecureField + Save/Remove. Keeps key entry next to the provider
// it belongs to rather than orphaned in the middle of Settings.

private struct TranslationSection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        // 1) Target language — primary, what the user almost always
        //    cares about most. Surfaced first.
        Section {
            Picker("Target language", selection: $viewModel.selectedOutputLanguageID) {
                ForEach(viewModel.supportedOutputLanguages) { language in
                    HStack {
                        Text(language.flag)
                        Text(language.name)
                    }
                    .tag(language.id)
                }
            }
        } header: {
            Text("Translate to")
        } footer: {
            Text("Every utterance — regardless of which language the speaker used — gets translated into this target language.")
        }

        // 2) Source language — secondary, defaults to Auto-detect.
        //    Manual picks are still available for users who want to
        //    force a specific speech-recognition profile (e.g. when
        //    speaking technical English with a strong accent that the
        //    auto-detector mistakes for another language).
        Section {
            Picker("Source language", selection: $viewModel.selectedSourceLanguageID) {
                ForEach(viewModel.supportedSourceLanguages) { language in
                    HStack {
                        Text(language.flag)
                        Text(language.name)
                    }
                    .tag(language.id)
                }
            }

            // When auto is on AND we've observed a language, surface
            // it inline as feedback so the user knows detection is
            // working without having to leave Settings.
            if viewModel.isSourceAutoDetect,
               let detected = viewModel.lastDetectedSourceLanguage {
                LabeledContent("Last detected") {
                    HStack(spacing: 4) {
                        Text(detected.flag)
                        Text(detected.name)
                            .foregroundColor(Constants.Colors.textSecondary)
                    }
                }
            }
        } header: {
            Text("Speaking language")
        } footer: {
            if viewModel.isSourceAutoDetect {
                Text("Auto-detect is recommended for multilingual meetings — the app figures out each speaker's language on the fly. iFLYTEK uses on-device detection as a fallback (no auto-detect on its server).")
            } else if viewModel.activeProviderID == .iflytek {
                Text("Locked to a specific language for iFLYTEK's recognizer. Switch to Auto-detect for mixed-language conversations.")
            } else {
                Text("Locked to a specific source language. OpenAI / Groq / Gemini all auto-detect natively — switching to Auto-detect frees them to do that.")
            }
        }
    }
}

/// Multi-provider overview. Each row is tappable — expanding reveals an
/// inline API-key editor for that provider. Today only OpenAI is wired
/// up to the realtime service, but keys for the other providers can
/// already be stored so they're ready when the integrations land.
/// Settings entry-point for the provider picker. Renders the visible
/// providers directly as a section in SettingsView — tapping a row
/// pushes straight into `ProviderDetailView` for that provider. There
/// used to be an intermediate "AI Providers" link → `ProviderListView`
/// page in between; that extra hop was redundant since the list there
/// was the only thing on the page, so it's collapsed away here.
private struct ProvidersSection: View {
    @ObservedObject var viewModel: TranslationViewModel
    /// Bumped from the credential editor (setup sheet, detail view) so
    /// this section re-evaluates "has key?" without us having to make
    /// Keychain itself observable.
    @State private var keychainVersion: Int = 0
    /// Phase 7B — drives the "+ Add provider" sheet.
    @State private var showingAddProviderSheet: Bool = false
    /// Phase 7B — Single source of truth for "which providers has
    /// the user opted into". The section now filters its three
    /// category lists through this store so disabled providers
    /// stay hidden until the user explicitly adds them via the
    /// sheet.
    @ObservedObject private var enabledStore: UserEnabledProvidersStore = .shared

    var body: some View {
        // Three sections, one screen — separates the three kinds
        // of API keys conceptually:
        //   1. Language Models — full translators (OpenAI, Qwen,
        //      iFLYTEK, Groq, OpenAI Cheap). One of these is the
        //      "active provider" at any time.
        //   2. Translation Plugins — MT engines that drop into an
        //      existing translator's pipeline (DeepSeek inside
        //      iFLYTEK Hybrid). They never become the active
        //      provider — they augment one.
        //   3. Speech Output — TTS voice engines (ElevenLabs,
        //      MiniMax) that play translated text. Configurable
        //      per translator under its Voice picker.
        //
        // Phase 7B — each section now only renders providers the
        // user has opted into (via onboarding or the "+ Add"
        // sheet). The total set of provider categories with
        // anything in them might be zero on a brand-new install,
        // so we show a fall-through empty-state row that doubles
        // as a CTA to add the first provider.
        Group {
            if languageModelProviders.isEmpty
                && mtEngineProviders.isEmpty
                && speechOutputProviders.isEmpty {
                Section {
                    emptyStateRow
                } footer: {
                    Text("Add at least one Language Model to start translating. Voice engines and translation plugins are optional add-ons you can layer on later.")
                }
            } else {
                if !languageModelProviders.isEmpty {
                    Section {
                        ForEach(languageModelProviders) { provider in
                            providerRow(for: provider)
                        }
                    } header: {
                        Text("Language Models")
                    } footer: {
                        Text("Pick which AI service powers the live translation. Tap a provider to manage its API key and settings.")
                    }
                }

                if !mtEngineProviders.isEmpty {
                    Section {
                        ForEach(mtEngineProviders) { provider in
                            providerRow(for: provider)
                        }
                    } header: {
                        Text("Translation Plugins")
                    } footer: {
                        Text("Optional MT engines that replace the translation layer inside another pipeline. Today: DeepSeek as a drop-in for OpenAI gpt-4o-mini in the iFLYTEK Hybrid path — reachable from inside China without VPN. Enable per pipeline under General → iFLYTEK Backend.")
                    }
                }

                if !speechOutputProviders.isEmpty {
                    Section {
                        ForEach(speechOutputProviders) { provider in
                            providerRow(for: provider)
                        }
                    } header: {
                        Text("Speech Output")
                    } footer: {
                        Text("TTS voice engines. Optional — text-only translators (OpenAI Cheap, Groq, iFLYTEK) default to iOS Voice. Configure one or both, then pick which to use per translator under each Language Model's settings.")
                    }
                }
            }

            // "+ Add provider" lives in its own pinned section
            // below everything else so it's always discoverable —
            // works regardless of whether the user has zero or
            // nine providers configured.
            if !addableProviders.isEmpty {
                Section {
                    Button {
                        showingAddProviderSheet = true
                    } label: {
                        Label("Add provider", systemImage: "plus.circle.fill")
                            .foregroundStyle(Constants.Colors.accent)
                    }
                }
            }
        }
        // Force the sections to rebuild when keys are added/removed
        // anywhere in the app — keychain isn't natively observable.
        .id(keychainVersion)
        .sheet(isPresented: $showingAddProviderSheet) {
            AddProviderSheet(
                viewModel: viewModel,
                candidates: addableProviders,
                onPicked: { provider in
                    enabledStore.enable(provider)
                    // The user immediately needs the detail view to
                    // paste the key — but we can't programmatically
                    // push a NavigationLink from a sheet. Closing
                    // the sheet drops them back on the providers
                    // list where the newly-enabled provider now
                    // appears with a "Needs setup" badge — they tap
                    // it to enter credentials. One extra tap, but
                    // no navigation-stack contortions.
                    showingAddProviderSheet = false
                }
            )
        }
    }

    // MARK: - Empty-state CTA

    private var emptyStateRow: some View {
        Button {
            showingAddProviderSheet = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Constants.Colors.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add your first provider")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Choose from OpenAI, iFLYTEK, Groq and more.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func providerRow(for provider: RealtimeProviderID) -> some View {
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

    // MARK: - Provider filtering

    /// Translators that ARE in the user's enabled set.
    /// Phase 7B: filter through `UserEnabledProvidersStore` so
    /// providers the user hasn't opted into stay hidden until
    /// they pick them from the "+ Add provider" sheet.
    private var languageModelProviders: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter {
            $0.isVisibleInUI &&
            ($0.kind == .realtime || $0.kind == .textPipeline) &&
            enabledStore.isEnabled($0)
        }
    }

    private var mtEngineProviders: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter {
            $0.isVisibleInUI && $0.kind == .mtEngine && enabledStore.isEnabled($0)
        }
    }

    private var speechOutputProviders: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter {
            $0.isVisibleInUI && $0.kind == .voiceEngine && enabledStore.isEnabled($0)
        }
    }

    /// Providers the user hasn't enabled yet — surface in the
    /// "+ Add" sheet. Hidden providers (Anthropic-scaffold,
    /// Gemini-cloud-complex) stay out so the picker doesn't show
    /// half-broken options.
    private var addableProviders: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter {
            $0.isVisibleInUI && !enabledStore.isEnabled($0)
        }
    }

    /// iFLYTEK needs all three of AppID + APIKey + APISecret; MiniMax
    /// needs API key + Group ID; everyone else just one key.
    private func providerHasCredentials(_ provider: RealtimeProviderID) -> Bool {
        switch provider {
        case .iflytek:
            return KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        case .miniMax:
            return KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil
        default:
            return KeychainHelper.shared.getAPIKey(for: provider) != nil
        }
    }
}

// MARK: - Phase 7B — Add Provider sheet

/// Sheet shown when the user taps "+ Add provider" in the AI
/// Providers section. Lists every visible provider the user
/// hasn't enabled yet, grouped by kind so they see Translators /
/// Translation Plugins / Voice Engines as separate buckets — same
/// mental model as the main list.
private struct AddProviderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: TranslationViewModel
    let candidates: [RealtimeProviderID]
    let onPicked: (RealtimeProviderID) -> Void

    private var translators: [RealtimeProviderID] {
        candidates.filter { $0.kind == .realtime || $0.kind == .textPipeline }
    }
    private var mtPlugins: [RealtimeProviderID] {
        candidates.filter { $0.kind == .mtEngine }
    }
    private var voiceEngines: [RealtimeProviderID] {
        candidates.filter { $0.kind == .voiceEngine }
    }

    var body: some View {
        NavigationStack {
            Form {
                if !translators.isEmpty {
                    Section {
                        ForEach(translators) { row(for: $0) }
                    } header: {
                        Text("Language Models")
                    } footer: {
                        Text("Full translation pipelines — one is the active provider at any time.")
                    }
                }
                if !mtPlugins.isEmpty {
                    Section {
                        ForEach(mtPlugins) { row(for: $0) }
                    } header: {
                        Text("Translation Plugins")
                    } footer: {
                        Text("MT engines that replace the translation layer inside another pipeline.")
                    }
                }
                if !voiceEngines.isEmpty {
                    Section {
                        ForEach(voiceEngines) { row(for: $0) }
                    } header: {
                        Text("Speech Output")
                    } footer: {
                        Text("TTS voice engines for text-only translators.")
                    }
                }
            }
            .navigationTitle("Add provider")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func row(for provider: RealtimeProviderID) -> some View {
        Button {
            onPicked(provider)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: providerSheetIcon(for: provider))
                    .font(.title3)
                    .foregroundStyle(Constants.Colors.accent)
                    .frame(width: 32, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.displayName)
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text(provider.shortRoleDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "plus")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Constants.Colors.accent)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func providerSheetIcon(for provider: RealtimeProviderID) -> String {
        switch provider {
        case .openAI:           return "bolt.fill"
        case .openAITranscribe: return "tag.fill"
        case .anthropic:        return "brain"
        case .gemini:           return "sparkle"
        case .iflytek:          return "globe.asia.australia.fill"
        case .groq:             return "speedometer"
        case .qwen:             return "waveform.and.person.filled"
        case .elevenLabs:       return "speaker.wave.3.fill"
        case .miniMax:          return "speaker.wave.2.bubble.left.fill"
        case .deepSeek:         return "bolt.horizontal.fill"
        }
    }
}

private struct ProviderRowHeader: View {
    let provider: RealtimeProviderID
    let isExpanded: Bool
    let hasKey: Bool
    let isActive: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundColor(provider.isAvailable ? Constants.Colors.accent : Constants.Colors.textSecondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(provider.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(provider.isAvailable ? Constants.Colors.textPrimary : Constants.Colors.textSecondary)
                    if hasKey {
                        Image(systemName: "key.fill")
                            .font(.caption2)
                            .foregroundColor(.green)
                    }
                    if isActive {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundColor(Constants.Colors.accent)
                    }
                }
                Text(roleDescription)
                    .font(.caption2)
                    .foregroundColor(Constants.Colors.textSecondary)
            }

            Spacer()

            statusBadge

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Constants.Colors.textSecondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .animation(.easeInOut(duration: 0.2), value: isExpanded)
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if provider.isAvailable {
            Text("Active")
                .font(.caption2.bold())
                .foregroundColor(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.15))
                .cornerRadius(6)
        } else {
            // Provider not yet wired up. Distinguish realtime vs
            // text-pipeline so user knows the architectural difference.
            Text(provider.kind == .textPipeline ? "Pipeline pending" : "Realtime pending")
                .font(.caption2.bold())
                .foregroundColor(Constants.Colors.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Constants.Colors.cardBackground)
                .cornerRadius(6)
        }
    }

    private var iconName: String {
        switch provider {
        case .openAI:           return "bolt.fill"
        case .openAITranscribe: return "tag.fill"          // budget-friendly variant of OpenAI
        case .anthropic:        return "brain"
        case .gemini:           return "sparkle"
        case .iflytek:          return "globe.asia.australia.fill"
        case .groq:             return "speedometer"
        case .qwen:             return "waveform.and.person.filled"   // voice-cloning realtime
        case .elevenLabs:       return "speaker.wave.3.fill"
        case .miniMax:          return "speaker.wave.2.bubble.left.fill"
        case .deepSeek:         return "bolt.horizontal.fill"
        }
    }

    private var roleDescription: String {
        switch provider {
        case .openAI:           return "Realtime translation · global default"
        case .openAITranscribe: return "Pipeline · gpt-4o-mini-transcribe + gpt-4o-mini · ~60× cheaper than Realtime"
        case .anthropic:        return "Reasoning · text pipeline (STT → Claude → TTS)"
        case .gemini:           return "Realtime fallback · global"
        case .iflytek:          return "Pipeline · IAT (STT) + xftrans (MT) + iOS TTS"
        case .groq:             return "Pipeline · Whisper (STT) + Llama (MT) + iOS TTS"
        case .qwen:             return "Realtime · Qwen3.5-LiveTranslate · 18 langs · voice cloning"
        case .elevenLabs:       return "Voice engine · premium TTS for text-only providers"
        case .miniMax:          return "Voice engine · China-friendly TTS (T2A v2)"
        case .deepSeek:         return "MT engine · DeepSeek chat plugin (no VPN needed)"
        }
    }
}

// MARK: - Provider detail panel (clean unified view)

/// The expanded settings panel for a provider. Replaces the older
/// stack of `ProviderKeyEditor` + `ProviderVoicePicker` +
/// `ProviderActivateButton` with a single visually-cohesive panel:
///
///   1. Status pills — at-a-glance: key state · active state · voice
///   2. Voice picker — menu-style row
///   3. API key — collapsed to a status row by default; tap "Edit" /
///      "Add API Key" to reveal the SecureField
///   4. Activate button — prominent CTA, disabled if no key / not available
///
/// Designed to match iOS Settings aesthetics — separators between rows,
/// secondary chevrons, monospaced obfuscated key display.
private struct ProviderDetailPanel: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel
    @Binding var keychainVersion: Int

    /// Persists per-provider so each provider's setup guide remembers
    /// its own expand/collapse state across sessions. Avoids the
    /// noisy state of having all three open at once when the user
    /// opens Settings for the first time.
    @AppStorage("settings.providerSetupGuide.expanded.openAI")           private var openAIGuideExpanded:           Bool = false
    @AppStorage("settings.providerSetupGuide.expanded.openAITranscribe") private var openAITranscribeGuideExpanded: Bool = false
    @AppStorage("settings.providerSetupGuide.expanded.groq")             private var groqGuideExpanded:             Bool = false
    @AppStorage("settings.providerSetupGuide.expanded.iflytek")          private var iflytekGuideExpanded:          Bool = false
    @AppStorage("settings.providerSetupGuide.expanded.qwen")             private var qwenGuideExpanded:             Bool = false
    @AppStorage("settings.providerSetupGuide.expanded.elevenLabs")       private var elevenLabsGuideExpanded:       Bool = false

    private var guideExpandedBinding: Binding<Bool> {
        switch provider {
        case .openAI:           return $openAIGuideExpanded
        case .openAITranscribe: return $openAITranscribeGuideExpanded
        case .groq:             return $groqGuideExpanded
        case .iflytek:          return $iflytekGuideExpanded
        case .qwen:             return $qwenGuideExpanded
        case .elevenLabs:       return $elevenLabsGuideExpanded
        default:                return .constant(false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ProviderStatusPills(provider: provider, viewModel: viewModel)

            DetailDivider()

            ProviderVoiceRow(provider: provider, viewModel: viewModel)

            // Groq-only: speed vs quality preset row.
            if provider == .groq {
                DetailDivider()
                GroqQualityModeRow(viewModel: viewModel)
            }

            DetailDivider()

            // iFLYTEK uses a three-credential bundle (AppID + APIKey +
            // APISecret) so its row is a dedicated multi-field editor.
            // Everyone else uses the single-key editor.
            if provider.requiresMultiCredential {
                IFlytekCredentialsRow(
                    viewModel: viewModel,
                    keychainVersion: $keychainVersion
                )
            } else {
                ProviderKeyRow(
                    provider: provider,
                    viewModel: viewModel,
                    keychainVersion: $keychainVersion
                )
            }

            // "How to get an API key" — collapsible setup guide. Same
            // content shown in the first-launch onboarding flow, so
            // returning users who skipped onboarding (or are switching
            // to a new provider) can read the exact same steps without
            // leaving Settings. The guide is collapsed by default to
            // avoid stealing vertical space from the settings row.
            if RealtimeProviderID.providersWithSetupGuide.contains(provider) {
                DetailDivider()
                ProviderSetupGuideDisclosure(
                    provider: provider,
                    isExpanded: guideExpandedBinding
                )
            }

            if provider.kind == .textPipeline && provider != .groq {
                // Groq has its own dedicated mode row above, so the
                // generic "pipeline" hint would be redundant. For Anthropic
                // / future text-pipeline providers, keep showing it.
                DetailDivider()
                pipelineHint
            }

            ProviderActivateButton(provider: provider, viewModel: viewModel)
                .padding(.top, 14)
        }
        .padding(.vertical, 4)
    }

    private var pipelineHint: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundColor(Constants.Colors.accent)
            Text("\(provider.displayName) uses a 3-stage pipeline (STT → \(provider.displayName) → TTS) rather than a single realtime socket. Voice applies to the TTS stage.")
                .font(.caption2)
                .foregroundColor(Constants.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.vertical, 10)
    }
}

// MARK: - Setup guide disclosure

/// Collapsible wrapper around `ProviderSetupGuide` for the Settings →
/// AI Providers panel. Shows a row with "How to get an API key" and a
/// chevron; expands to reveal the full setup guide content. Tap-to-toggle
/// + persisted expand-state means the user can read the steps at any
/// time without re-opening the onboarding sheet.
private struct ProviderSetupGuideDisclosure: View {
    let provider: RealtimeProviderID
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "questionmark.circle")
                        .font(.callout)
                        .foregroundColor(Constants.Colors.accent)
                    Text("How to get an API key")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Constants.Colors.textSecondary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                ProviderSetupGuide(provider: provider)
                    .padding(.top, 6)
                    .padding(.bottom, 10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

// MARK: - Status pills

private struct ProviderStatusPills: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel

    private var hasKey: Bool {
        if provider == .iflytek {
            return KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        }
        return KeychainHelper.shared.getAPIKey(for: provider) != nil
    }

    private var isActive: Bool {
        viewModel.isProviderActive(provider)
    }

    private var voiceName: String {
        let id = viewModel.selectedVoiceID(for: provider)
        return provider.availableVoices.first { $0.id == id }?.displayName ?? id
    }

    var body: some View {
        HStack(spacing: 6) {
            statusPill(
                label: hasKey ? "Key configured" : "No key",
                icon: hasKey ? "checkmark.circle.fill" : "circle",
                tint: hasKey ? .green : Constants.Colors.textSecondary
            )

            statusPill(
                label: isActive ? "Active" : "Inactive",
                icon: isActive ? "checkmark.circle.fill" : "circle",
                tint: isActive ? Constants.Colors.accent : Constants.Colors.textSecondary
            )

            statusPill(
                label: voiceName,
                icon: "speaker.wave.2.fill",
                tint: Constants.Colors.textSecondary
            )

            Spacer(minLength: 0)
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private func statusPill(label: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(label)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .foregroundColor(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12))
        .clipShape(Capsule())
    }
}

// MARK: - Voice row

// Hoisted from `private` to internal so the new ProviderDetailView
// (in a separate file) can reuse it without a second implementation.
struct ProviderVoiceRow: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel

    private var selectedID: String {
        viewModel.selectedVoiceID(for: provider)
    }

    private var selectedVoice: ProviderVoice {
        provider.availableVoices.first { $0.id == selectedID }
            ?? provider.availableVoices.first
            ?? ProviderVoice(id: "alloy", displayName: "Alloy", description: "Default")
    }

    var body: some View {
        Menu {
            ForEach(provider.availableVoices) { voice in
                Button {
                    viewModel.setVoiceID(voice.id, for: provider)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(voice.displayName)
                            Text(voice.description)
                                .font(.caption2)
                        }
                        if voice.id == selectedID {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.callout)
                    .foregroundColor(Constants.Colors.accent)
                    .frame(width: 22)

                Text("Voice")
                    .font(.subheadline)
                    .foregroundColor(Constants.Colors.textPrimary)

                Spacer()

                Text(selectedVoice.displayName)
                    .font(.subheadline)
                    .foregroundColor(Constants.Colors.textSecondary)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Constants.Colors.textSecondary)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Key row (collapsed status + on-demand editor)

private struct ProviderKeyRow: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel
    @Binding var keychainVersion: Int

    @State private var isEditing = false
    @State private var draft = ""
    @State private var hasStoredKey = false
    @State private var showRemoveConfirmation = false
    @FocusState private var keyFieldFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            statusBar
            if isEditing {
                editor
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 10)
        .onAppear {
            hasStoredKey = KeychainHelper.shared.getAPIKey(for: provider) != nil
        }
        .confirmationDialog(
            "Remove the \(provider.displayName) API key?",
            isPresented: $showRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) { deleteKey() }
            Button("Cancel", role: .cancel) {}
        }
    }

    // Top row: icon + label + status + action
    private var statusBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "key.fill")
                .font(.callout)
                .foregroundColor(Constants.Colors.accent)
                .frame(width: 22)

            Text("API Key")
                .font(.subheadline)
                .foregroundColor(Constants.Colors.textPrimary)

            Spacer()

            if hasStoredKey {
                Text("Configured")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.green)
            } else {
                Text("Not set")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
            }

            // Action button: open editor (collapsed → revealed)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isEditing {
                        // Cancel editing
                        isEditing = false
                        draft = ""
                        keyFieldFocused = false
                    } else {
                        isEditing = true
                        draft = ""
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            keyFieldFocused = true
                        }
                    }
                }
            } label: {
                Text(actionLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Constants.Colors.accent)
            }
            .buttonStyle(.plain)
        }
    }

    private var actionLabel: String {
        if isEditing { return "Cancel" }
        return hasStoredKey ? "Replace" : "Add"
    }

    // Editor (only visible when isEditing)
    private var editor: some View {
        VStack(spacing: 10) {
            SecureField("Paste your \(provider.displayName) API key", text: $draft)
                .focused($keyFieldFocused)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.subheadline.monospaced())
                .padding(10)
                .background(Constants.Colors.background)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                )
                .cornerRadius(8)

            HStack(spacing: 8) {
                if hasStoredKey {
                    Button(role: .destructive) {
                        showRemoveConfirmation = true
                    } label: {
                        Label("Remove", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                Button {
                    saveKey()
                } label: {
                    Label("Save", systemImage: "checkmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .toolbar {
            if keyFieldFocused {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { keyFieldFocused = false }
                }
            }
        }
    }

    private func saveKey() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // OpenAI and OpenAI Cheap share the same Keychain slot, so saving
        // via the OpenAI fast path (which also reconnects the realtime
        // service) keeps both providers in sync without code duplication.
        if provider == .openAI || provider == .openAITranscribe {
            viewModel.setAPIKey(trimmed)
        } else {
            KeychainHelper.shared.saveAPIKey(trimmed, for: provider)
            viewModel.configureProviderKey(trimmed, for: provider)
        }
        viewModel.refreshAPIKeyConfiguredStatus()
        hasStoredKey = true
        draft = ""
        keychainVersion &+= 1

        withAnimation(.easeInOut(duration: 0.2)) {
            isEditing = false
        }
        keyFieldFocused = false
    }

    private func deleteKey() {
        viewModel.clearProviderKey(provider)
        viewModel.refreshAPIKeyConfiguredStatus()
        hasStoredKey = false
        draft = ""
        keychainVersion &+= 1

        withAnimation(.easeInOut(duration: 0.2)) {
            isEditing = false
        }
    }
}

// MARK: - iFLYTEK three-credential row
//
// iFLYTEK identifies a project by AppID + APIKey + APISecret. All three
// are required for both IAT (speech recognition) and xftrans
// (translation) endpoints. This row presents the existing-credentials
// status, an expand-to-edit toggle, and three SecureFields when editing.

private struct IFlytekCredentialsRow: View {
    @ObservedObject var viewModel: TranslationViewModel
    @Binding var keychainVersion: Int

    @State private var isEditing = false
    @State private var appIDDraft = ""
    @State private var apiKeyDraft = ""
    @State private var apiSecretDraft = ""
    @State private var hasStoredCredentials = false
    @State private var showRemoveConfirmation = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case appID, apiKey, apiSecret }

    var body: some View {
        VStack(spacing: 8) {
            statusBar
            if isEditing {
                editor
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 10)
        .onAppear {
            hasStoredCredentials = KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        }
        .confirmationDialog(
            "Remove iFLYTEK credentials?",
            isPresented: $showRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) { deleteCredentials() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "key.fill")
                .font(.callout)
                .foregroundColor(Constants.Colors.accent)
                .frame(width: 22)

            Text("AppID + APIKey + APISecret")
                .font(.subheadline)
                .foregroundColor(Constants.Colors.textPrimary)

            Spacer()

            if hasStoredCredentials {
                Text("Configured")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.green)
            } else {
                Text("Not set")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isEditing {
                        isEditing = false
                        clearDrafts()
                        focusedField = nil
                    } else {
                        isEditing = true
                        clearDrafts()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            focusedField = .appID
                        }
                    }
                }
            } label: {
                Text(actionLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Constants.Colors.accent)
            }
            .buttonStyle(.plain)
        }
    }

    private var actionLabel: String {
        if isEditing { return "Cancel" }
        return hasStoredCredentials ? "Replace" : "Add"
    }

    private var editor: some View {
        VStack(spacing: 8) {
            credentialField(
                title: "AppID",
                placeholder: "8-char project AppID",
                text: $appIDDraft,
                field: .appID
            )
            credentialField(
                title: "APIKey",
                placeholder: "32-char API key",
                text: $apiKeyDraft,
                field: .apiKey
            )
            credentialField(
                title: "APISecret",
                placeholder: "32-char API secret",
                text: $apiSecretDraft,
                field: .apiSecret
            )

            HStack(spacing: 8) {
                if hasStoredCredentials {
                    Button(role: .destructive) {
                        showRemoveConfirmation = true
                    } label: {
                        Label("Remove", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                Button {
                    saveCredentials()
                } label: {
                    Label("Save", systemImage: "checkmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!allDraftsFilled)
            }

            Text("Find these in console-global.xfyun.cn → your app → Service Interface Authentication.")
                .font(.caption2)
                .foregroundColor(Constants.Colors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toolbar {
            if focusedField != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                }
            }
        }
    }

    @ViewBuilder
    private func credentialField(title: String,
                                 placeholder: String,
                                 text: Binding<String>,
                                 field: Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundColor(Constants.Colors.textSecondary)
            SecureField(placeholder, text: text)
                .focused($focusedField, equals: field)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.subheadline.monospaced())
                .padding(10)
                .background(Constants.Colors.background)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                )
                .cornerRadius(8)
        }
    }

    private var allDraftsFilled: Bool {
        !appIDDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiSecretDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func clearDrafts() {
        appIDDraft = ""
        apiKeyDraft = ""
        apiSecretDraft = ""
    }

    private func saveCredentials() {
        let app = appIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = apiSecretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty, !key.isEmpty, !secret.isEmpty else { return }

        viewModel.configureIFlytekCredentials(appID: app, apiKey: key, apiSecret: secret)
        hasStoredCredentials = true
        clearDrafts()
        keychainVersion &+= 1

        withAnimation(.easeInOut(duration: 0.2)) {
            isEditing = false
        }
        focusedField = nil
    }

    private func deleteCredentials() {
        viewModel.clearIFlytekCredentials()
        hasStoredCredentials = false
        clearDrafts()
        keychainVersion &+= 1

        withAnimation(.easeInOut(duration: 0.2)) {
            isEditing = false
        }
    }
}

// MARK: - Groq quality-vs-cost preset row
//
// Two-state segmented picker between "Fast & Cheap" and "Higher Quality"
// — drives the GroqQualityMode setting (which Whisper + Llama models the
// service uses). Includes a small caption below explaining the trade-off
// in latency + price.
// Hoisted from `private` to internal — see ProviderVoiceRow note above.
struct GroqQualityModeRow: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "dial.high.fill")
                    .font(.callout)
                    .foregroundColor(Constants.Colors.accent)
                    .frame(width: 22)

                Text("Mode")
                    .font(.subheadline)
                    .foregroundColor(Constants.Colors.textPrimary)

                Spacer()

                Picker("Mode", selection: $viewModel.groqQualityMode) {
                    ForEach(GroqQualityMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
            }
            .padding(.vertical, 6)

            Text(viewModel.groqQualityMode.summary)
                .font(.caption2)
                .foregroundColor(Constants.Colors.textSecondary)
                .padding(.leading, 32)
        }
    }
}

private struct DetailDivider: View {
    var body: some View {
        Rectangle()
            .fill(Constants.Colors.cardBorder)
            .frame(height: 1)
    }
}

// MARK: - Legacy components removed
//
// The old ProviderKeyEditor + ProviderVoicePicker were a "tall vertical
// stack of cards" layout that felt cluttered. They've been replaced by
// the unified `ProviderDetailPanel` above. Keeping their definitions out
// of the file keeps the Settings code surface lean.

#if false  // Legacy disabled
private struct ProviderKeyEditor: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel
    @Binding var keychainVersion: Int

    @State private var draft: String = ""
    @State private var hasStoredKey: Bool = false
    @State private var savedFlash: Bool = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !provider.isAvailable {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundColor(Constants.Colors.accent)
                    Text(notAvailableMessage)
                        .font(.caption)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SecureField(hasStoredKey ? "Enter new key to replace stored one" : "Paste \(provider.displayName) API key", text: $draft)
                .focused($isFocused)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.subheadline.monospaced())
                .padding(10)
                .background(Constants.Colors.background)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                )
                .cornerRadius(8)

            HStack(spacing: 10) {
                statusLabel
                Spacer()

                if hasStoredKey {
                    Button(role: .destructive) {
                        deleteKey()
                    } label: {
                        Label("Remove", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    saveKey()
                } label: {
                    Label(
                        savedFlash ? "Saved" : (hasStoredKey ? "Update" : "Save"),
                        systemImage: savedFlash ? "checkmark" : "checkmark.circle"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(Constants.Colors.cardBackground.opacity(0.5))
        .cornerRadius(10)
        .onAppear {
            hasStoredKey = KeychainHelper.shared.getAPIKey(for: provider) != nil
        }
        .toolbar {
            if isFocused {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isFocused = false }
                }
            }
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        if hasStoredKey {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.green)
                Text("Key stored")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.green)
            }
        } else {
            Text("No key configured")
                .font(.caption)
                .foregroundColor(Constants.Colors.textSecondary)
        }
    }

    private func saveKey() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // For OpenAI (the legacy single-key path), route through the view
        // model so the realtime service picks up the new key and
        // reconnects. OpenAI Cheap shares the same Keychain slot so it
        // goes through the same path. For other providers, store the key
        // + configure their service if one exists. Either way, refresh
        // the view model's "is configured" tracking for the active
        // provider.
        if provider == .openAI || provider == .openAITranscribe {
            viewModel.setAPIKey(trimmed)
        } else {
            KeychainHelper.shared.saveAPIKey(trimmed, for: provider)
            viewModel.configureProviderKey(trimmed, for: provider)
        }
        viewModel.refreshAPIKeyConfiguredStatus()

        hasStoredKey = true
        draft = ""
        isFocused = false
        keychainVersion &+= 1
        flashSaved()
    }

    private func deleteKey() {
        viewModel.clearProviderKey(provider)
        viewModel.refreshAPIKeyConfiguredStatus()
        hasStoredKey = false
        draft = ""
        keychainVersion &+= 1
    }

    private func flashSaved() {
        withAnimation(.easeInOut(duration: 0.2)) {
            savedFlash = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            withAnimation(.easeInOut(duration: 0.2)) {
                savedFlash = false
            }
        }
    }

    private var notAvailableMessage: String {
        switch provider {
        case .anthropic:
            return "Claude has no native realtime audio API. The planned integration is a 3-stage pipeline: Whisper (OpenAI) for speech-to-text, Claude for translation, OpenAI TTS for the voice. Your Anthropic key will be used for the Claude stage. Activation pending."
        case .gemini:
            return "Google Gemini Live (\(provider.documentedEndpoint)) is scaffolded but not yet activated. Your key is stored securely; the WebSocket integration ships in an upcoming release."
        case .iflytek:
            return "iFLYTEK Spark requires HMAC-signed WebSocket connections — protocol implementation is scaffolded. Your key is stored ready for activation."
        case .openAI, .openAITranscribe, .groq, .qwen, .elevenLabs, .miniMax:
            // Fully wired up — nothing to warn about. ElevenLabs and
            // MiniMax are TTS voice engines, not translators, but
            // their credential storage + speech routing IS active.
            return ""
        }
    }
}

/// Voice picker that lives inside an expanded provider row. Shows the
/// list of voices for the given provider; selection is persisted via
/// the view model and propagated to the realtime service for OpenAI.
private struct ProviderVoicePicker: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel

    private var selectedVoiceID: String {
        viewModel.selectedVoiceID(for: provider)
    }

    private var selectedVoice: ProviderVoice {
        provider.availableVoices.first { $0.id == selectedVoiceID }
            ?? provider.availableVoices.first
            ?? ProviderVoice(id: "alloy", displayName: "Alloy", description: "Default")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.accent)
                Text("Output Voice")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                Spacer()
            }

            Menu {
                ForEach(provider.availableVoices) { voice in
                    Button {
                        viewModel.setVoiceID(voice.id, for: provider)
                    } label: {
                        VStack(alignment: .leading) {
                            HStack {
                                Text(voice.displayName)
                                if voice.id == selectedVoiceID {
                                    Spacer()
                                    Image(systemName: "checkmark")
                                }
                            }
                            Text(voice.description)
                                .font(.caption2)
                        }
                    }
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedVoice.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(Constants.Colors.textPrimary)
                        Text(selectedVoice.description)
                            .font(.caption2)
                            .foregroundColor(Constants.Colors.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption)
                        .foregroundColor(Constants.Colors.textSecondary)
                }
                .padding(10)
                .background(Constants.Colors.background)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                )
                .cornerRadius(8)
            }
            .buttonStyle(.plain)

            if !provider.isAvailable {
                Text("Voice will be used once \(provider.displayName) integration goes live.")
                    .font(.caption2)
                    .foregroundColor(Constants.Colors.textSecondary)
            }
        }
        .padding(12)
        .background(Constants.Colors.cardBackground.opacity(0.5))
        .cornerRadius(10)
    }
}
#endif  // Legacy disabled

/// Activate button — the panel's primary CTA. Switches the active
/// realtime backend to this provider. Disabled when the provider isn't
/// wired up, has no key, or is already active.
private struct ProviderActivateButton: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel

    private var isActive: Bool {
        viewModel.isProviderActive(provider)
    }

    private var hasKey: Bool {
        if provider == .iflytek {
            return KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        }
        return KeychainHelper.shared.getAPIKey(for: provider) != nil
    }

    private var isDisabled: Bool {
        !provider.isAvailable || !hasKey || isActive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                viewModel.activeProviderID = provider
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "power.circle.fill")
                        .font(.body)
                    Text(buttonLabel)
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .foregroundColor(foregroundColor)
                .background(backgroundColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(borderColor, lineWidth: 1)
                )
                .cornerRadius(10)
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)

            if let hint = disabledHint {
                HStack(spacing: 4) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                    Text(hint)
                        .font(.caption2)
                }
                .foregroundColor(Constants.Colors.textSecondary)
            }
        }
    }

    private var buttonLabel: String {
        if isActive { return "Currently Active" }
        return "Use as Active Backend"
    }

    private var foregroundColor: Color {
        if isActive { return Constants.Colors.accent }
        if isDisabled { return Constants.Colors.textSecondary }
        return .white
    }

    private var backgroundColor: Color {
        if isActive { return Constants.Colors.accent.opacity(0.18) }
        if isDisabled { return Constants.Colors.cardBackground }
        return Constants.Colors.accent
    }

    private var borderColor: Color {
        if isActive { return Constants.Colors.accent }
        if isDisabled { return Constants.Colors.cardBorder }
        return Constants.Colors.accent
    }

    private var disabledHint: String? {
        if isActive { return nil }
        if !provider.isAvailable {
            return "Integration not yet live — can't activate."
        }
        if !hasKey {
            return "Add an API key above to activate this provider."
        }
        return nil
    }
}

private struct AudioLatencySection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Section {
            Picker("Mode", selection: $viewModel.audioLatencyMode) {
                ForEach(AudioLatencyMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(viewModel.audioLatencyMode.shortDescription)
                .font(.caption)
                .foregroundColor(Constants.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Audio Latency")
        } footer: {
            Text("Controls how much audio is collected before each upload to the realtime endpoint. Lower latency = faster perceived translation but more network traffic. On a flaky VPN, prefer Balanced or Stable. Changes apply immediately, even mid-recording.")
        }

        // Microphone sensitivity slider — applies a linear gain
        // factor to captured samples before upload. Lives in its
        // own section so the headline tap target is clearly
        // separated from the latency picker above.
        Section {
            HStack(spacing: 12) {
                Image(systemName: "mic.fill")
                    .foregroundColor(Constants.Colors.accent)
                    .frame(width: 22)
                Slider(value: $viewModel.microphoneGain, in: 1.0...4.0, step: 0.1)
                Text("\(String(format: "%.1f", viewModel.microphoneGain))×")
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundColor(Constants.Colors.textPrimary)
                    .frame(width: 44, alignment: .trailing)
            }

            // Quick presets — Apple's HIG suggests this for sliders
            // where a non-trivial number of users land on the same
            // discrete values (here: unity / mild / strong boost).
            HStack(spacing: 8) {
                gainPresetButton(value: 1.0, label: "Normal")
                gainPresetButton(value: 1.5, label: "Quiet")
                gainPresetButton(value: 2.5, label: "Whisper")
                gainPresetButton(value: 4.0, label: "Max")
            }
        } header: {
            Text("Mic Sensitivity")
        } footer: {
            Text("Boost quiet speakers, distant microphones, or chest-pocket placement. Higher values may distort loud speech — start at 1.5× and only go higher if you still struggle to be heard.")
        }
    }

    private func gainPresetButton(value: Float, label: String) -> some View {
        Button {
            viewModel.microphoneGain = value
        } label: {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundColor(abs(viewModel.microphoneGain - value) < 0.05
                                 ? .white
                                 : Constants.Colors.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .background(
                    Capsule().fill(abs(viewModel.microphoneGain - value) < 0.05
                                   ? Constants.Colors.accent
                                   : Constants.Colors.accent.opacity(0.12))
                )
        }
        .buttonStyle(.plain)
    }
}

/// Live-translation font-size picker. Lets the user scale the
/// on-screen translation text to comfortable size — particularly
/// useful when the iPhone sits across the table during a meeting
/// and someone else needs to read along.
private struct LiveDisplaySection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Section {
            Picker("Text size", selection: $viewModel.liveTranslationFontSize) {
                ForEach(LiveTranslationFontSize.allCases) { size in
                    Text(size.displayName).tag(size)
                }
            }
            .pickerStyle(.segmented)

            // Live preview row — same text used in the actual transcript
            // card, rendered at the selected size so the user can pick by
            // eye instead of by label alone.
            Text("The quick brown fox jumps over the lazy dog.")
                .font(.system(size: viewModel.liveTranslationFontSize.pointSize,
                              weight: .semibold,
                              design: .default))
                .foregroundColor(Constants.Colors.textPrimary)
                .lineSpacing(4)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Live Translation Display")
        } footer: {
            Text("Sets the font size of the translation text on the Translate screen. The preview above shows the chosen size. Changes apply immediately, even mid-session.")
        }
    }
}

private struct AISummarySection: View {
    @ObservedObject var viewModel: TranslationViewModel
    @FocusState private var promptFieldFocused: Bool
    /// Local draft buffer. SwiftUI rebinds against this on every keystroke,
    /// but we only persist into the view model (and therefore UserDefaults)
    /// after `debounceInterval` of inactivity. This eliminates the
    /// per-keystroke Form re-layout when the user types a long prompt.
    @State private var draft: String = ""
    @State private var commitTask: Task<Void, Never>?
    private let debounceInterval: TimeInterval = 0.4

    private static let presets: [(label: String, value: String)] = [
        ("Default (action items, decisions, risks)", ""),
        ("Sales call",
         "This is a sales conversation. Highlight customer objections, buying signals, pricing discussion, and required follow-ups."),
        ("Technical / engineering",
         "Focus on technical decisions, system risks, dependencies, deadlines, and required engineering work."),
        ("Customer interview",
         "Treat this as a user research interview. Highlight pain points, desired outcomes, current workarounds, and quotable observations."),
        ("Status update",
         "Treat this as a project status update. Highlight progress made, blockers, owner assignments, and dates.")
    ]

    var body: some View {
        Section {
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Example: \"Focus on customer objections and required follow-ups.\"")
                        .foregroundColor(Constants.Colors.textSecondary.opacity(0.6))
                        .font(.subheadline)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $draft)
                    .focused($promptFieldFocused)
                    .font(.subheadline)
                    .frame(minHeight: 88)
                    .scrollContentBackground(.hidden)
            }

            Menu {
                ForEach(Self.presets, id: \.label) { preset in
                    Button(preset.label) {
                        draft = preset.value
                        viewModel.summaryCustomInstructions = preset.value
                    }
                }
            } label: {
                Label("Use Preset", systemImage: "wand.and.stars")
            }

            if !draft.isEmpty {
                Button(role: .destructive) {
                    draft = ""
                    viewModel.summaryCustomInstructions = ""
                } label: {
                    Label("Clear Custom Instructions", systemImage: "trash")
                }
            }
        } header: {
            Text("AI Summary")
        } footer: {
            Text("Optional. These instructions are added on top of the default prompt so the AI focuses on what matters to you. Empty = use the default (action items, decisions, risks, next steps). Summaries are generated with gpt-4o-mini via your OpenAI key.")
        }
        .toolbar {
            if promptFieldFocused {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        promptFieldFocused = false
                    }
                }
            }
        }
        .onAppear {
            draft = viewModel.summaryCustomInstructions
        }
        .onChange(of: draft) { _, newValue in
            // Debounced commit. Cancels any pending commit and only
            // persists after typing pauses — keeps the Form responsive.
            commitTask?.cancel()
            commitTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(debounceInterval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if viewModel.summaryCustomInstructions != newValue {
                    viewModel.summaryCustomInstructions = newValue
                }
            }
        }
    }
}

/// Simple Audio section: a single ON/OFF toggle, the output route
/// (AirPods / speaker / Bluetooth), and a Test button. The previous
/// four-way SpeechOutputMode picker was retired — the "which voice"
/// question moved INTO each provider's detail page (Voice section),
/// so users no longer juggle two intertwined choices in two different
/// menus. Whether the model speaks (native vs iOS vs ElevenLabs) is
/// derived automatically from the active provider's capabilities +
/// its voice preference.
private struct HeadphonesSection: View {
    @ObservedObject var viewModel: TranslationViewModel

    /// Short, human-readable description of the voice the user will
    /// hear right now — given audio is on, the active provider, and
    /// that provider's voice preference. Used as the section footer
    /// so the user can confirm at a glance what audio toggling on
    /// will produce.
    private var currentVoiceDescription: String {
        guard viewModel.isAudioEnabled else { return "Audio is off — translation appears on screen only." }
        let provider = viewModel.activeProviderID
        if provider.hasNativeAudio {
            return "Audio plays through \(provider.displayName)'s built-in voice."
        }
        let pref = viewModel.providerVoicePreferences[provider.rawValue] ?? .iosVoice
        switch pref {
        case .iosVoice:
            return "Audio uses the iOS built-in voice for the target language. Change this under AI Providers → \(provider.displayName)."
        case .elevenLabs:
            let hasKey = (KeychainHelper.shared.getAPIKey(for: .elevenLabs)?.isEmpty == false)
            if hasKey {
                return "Audio uses ElevenLabs. Change the voice under Speech Output → ElevenLabs."
            }
            return "ElevenLabs picked for \(provider.displayName) but no key configured — falling back to the iOS voice. Add a key under Speech Output → ElevenLabs."
        case .miniMax:
            let hasBundle = (KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil)
            if hasBundle {
                return "Audio uses MiniMax. Change the voice under Speech Output → MiniMax."
            }
            return "MiniMax picked for \(provider.displayName) but no API key configured — falling back to the iOS voice. Add a key under Speech Output → MiniMax (Group ID is optional)."
        }
    }

    var body: some View {
        Section {
            Toggle(isOn: $viewModel.isAudioEnabled) {
                Label("Play translation audio", systemImage: "speaker.wave.2.fill")
            }

            LabeledContent("Output", value: viewModel.audioOutputRouteName)

            HStack {
                Label("Choose Output", systemImage: "airplayaudio")

                Spacer()

                AudioRoutePickerButton()
                    .frame(width: 44, height: 32)
            }

            // Phase 9P updated this warning. The receiver-only
            // case is the ONLY one where audio is unplayable now
            // (Phase 9P treats the speaker as a valid output).
            // Showing the warning then is correct, but the text
            // changed: we now offer to switch to speaker as an
            // alternative, not just headphones.
            if viewModel.isAudioEnabled && !viewModel.isExternalAudioOutputActive {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Output route too quiet")
                            .font(.subheadline.weight(.semibold))
                        Text("The translation would play through the iPhone earpiece (receiver) — that's too quiet to use as a translator output. Connect AirPods, headphones, Bluetooth, AirPlay, or switch \"Output Route\" below to \"iPhone Speaker\".")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            Button {
                viewModel.testSpokenTranslationOutput()
            } label: {
                Label("Test Audio", systemImage: "play.circle")
            }
            .disabled(!viewModel.isAudioEnabled || !viewModel.isExternalAudioOutputActive)

            // Phase 9S — global voice-engine picker in the Audio
            // section. Previously the voice engine could only be
            // changed inside each provider's detail page (Settings
            // → AI Providers → iFLYTEK → Voice), which was four
            // taps deep. This brings it to the top level so
            // Markus can flip iOS-Voice / ElevenLabs / MiniMax
            // in one place.
            //
            // The picker is bound to the ACTIVE provider's
            // preference. Switching the active provider in
            // Language Models or AI Providers automatically
            // updates this picker to reflect that provider's
            // saved voice. So each provider can still keep its
            // own preferred voice — this just exposes the
            // single most-relevant one.
            if !viewModel.activeProviderID.hasNativeAudio {
                Picker(selection: activeProviderVoiceBinding) {
                    ForEach(VoicePreference.allCases) { pref in
                        voicePickerRow(for: pref)
                            .tag(pref)
                    }
                } label: {
                    Label("Voice Engine", systemImage: "waveform.circle")
                }
            }

            // Section 1 (Phase 3) — input source preference.
            // Surfaces the AirPods-degrade-translation fix to the
            // user. Default is iPhone Microphone; users who want
            // headset duplex can flip to Headset Microphone.
            Picker(selection: $viewModel.audioInputPreference) {
                ForEach(AudioInputPreference.allCases) { pref in
                    Text(pref.displayName).tag(pref)
                }
            } label: {
                Label("Microphone Source", systemImage: "mic.circle")
            }

            // Section 1.1 (Phase 3) — output route preference.
            // Sister to Microphone Source. `Automatic` matches the
            // platform-default "speaker if nothing plugged in,
            // headphones if there are". `iPhone Speaker` forces
            // loudspeaker even with headphones connected; useful
            // for sharing a translation with someone next to you.
            // `Headphones` removes the .defaultToSpeaker option so
            // private listening through the receiver is possible.
            Picker(selection: $viewModel.audioOutputPreference) {
                ForEach(AudioOutputPreference.allCases) { pref in
                    Text(pref.displayName).tag(pref)
                }
            } label: {
                Label("Output Route", systemImage: "speaker.wave.2.circle")
            }

            // Section 1.3 (Phase 3) — live read-out of the resolved
            // input/output route + sample rate so the user can verify
            // the preference is taking effect.
            ActiveAudioRouteRow(viewModel: viewModel)

            // Aufgabe 4B — iFLYTEK Hotword domain selection. The
            // active set is encoded into `business.personal_word` on
            // the next IAT session start. Off by default; users opt
            // in per domain.
            IFlytekHotwordSection()

            // Section 7 — Native iPhone Voice override. Applies to
            // providers that ship their own streamed neural voice
            // (OpenAI Realtime, Qwen, Gemini). With this on the
            // pipeline falls back to AVSpeechSynthesizer.
            Toggle(isOn: $viewModel.useNativeIOSVoiceOverride) {
                Label("Use Native iPhone Voice", systemImage: "iphone.gen3")
            }

            // Section 3 — Meeting Mode toggle. Hides the chrome on
            // the main screen so the transcript card claims the
            // whole viewport. Convenient for conference-table use.
            Toggle(isOn: $viewModel.isMeetingModeEnabled) {
                Label("Meeting Mode", systemImage: "rectangle.expand.vertical")
            }
        } header: {
            Text("Audio")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(currentVoiceDescription)

                Text("Audio is restricted to external outputs (AirPods, wired earbuds, Bluetooth, AirPlay, USB DAC, car audio). The iPhone's built-in speaker is intentionally disabled — translations are private to the listener and would feed back into the microphone over the speaker.")
                    .foregroundStyle(.secondary)

                if viewModel.useNativeIOSVoiceOverride {
                    Text("Native voice override is ON — even providers that stream their own audio fall back to the iOS voice. Stable across reconnects but less natural than provider neural voices.")
                        .foregroundStyle(.secondary)
                }

                if viewModel.isMeetingModeEnabled {
                    Text("Meeting Mode is ON — main screen collapses the header / status bar so the transcript card gets the entire viewport. Start / Stop floats in the bottom-right corner.")
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Phase 9S — Voice engine picker helpers

    /// Two-way binding to the active provider's voice preference
    /// in the view model's dictionary. Reads the saved entry
    /// (default `.iosVoice` if unset) and writes the new pick
    /// back to the same key. Switching the active provider in
    /// AI Providers triggers a SwiftUI invalidation that
    /// re-evaluates the binding's getter, so the picker
    /// naturally reflects whichever provider is active right now.
    private var activeProviderVoiceBinding: Binding<VoicePreference> {
        Binding<VoicePreference>(
            get: {
                let id = viewModel.activeProviderID.rawValue
                return viewModel.providerVoicePreferences[id] ?? .iosVoice
            },
            set: { newValue in
                let id = viewModel.activeProviderID.rawValue
                viewModel.providerVoicePreferences[id] = newValue
            }
        )
    }

    /// Picker-row builder that shows the voice option plus a
    /// hint about its credential status. ElevenLabs and MiniMax
    /// rows show a small "key missing — falls back to iOS Voice"
    /// note when the API key isn't configured, so the user
    /// understands BEFORE picking that the option will silently
    /// fall back. iOS Voice has no credential.
    @ViewBuilder
    private func voicePickerRow(for pref: VoicePreference) -> some View {
        switch pref {
        case .iosVoice:
            HStack {
                Image(systemName: "iphone.gen3")
                    .frame(width: 22)
                Text("iOS Voice")
                Spacer()
                Text("free · offline")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        case .elevenLabs:
            let hasKey = (KeychainHelper.shared.getAPIKey(for: .elevenLabs)?.isEmpty == false)
            HStack {
                Image(systemName: "waveform")
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("ElevenLabs Voice")
                    if !hasKey {
                        Text("no key — falls back to iOS Voice")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                if hasKey {
                    Text("cloud · best quality")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        case .miniMax:
            let hasBundle = (KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil)
            HStack {
                Image(systemName: "globe.asia.australia")
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("MiniMax Voice")
                    if !hasBundle {
                        Text("no key — falls back to iOS Voice")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                if hasBundle {
                    Text("cloud · China-accessible")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// Section 1.3 (Phase 3) — Active Audio Route read-out. Polled
/// every 2 seconds (cheap — three property reads on AVAudioSession)
/// because AVAudioSession route-change notifications are still
/// delivered AFTER iOS settles, leaving the visible reading stale
/// for the half-second between event and refresh.
///
/// Compact "Show details" disclosure to keep the Settings list calm
/// — users who don't care never see the metrics, users debugging
/// audio routing have everything visible with one tap.
private struct ActiveAudioRouteRow: View {
    @ObservedObject var viewModel: TranslationViewModel
    @State private var snapshot: AudioCaptureService.ActiveRouteSnapshot?
    @State private var showDetails: Bool = false

    private let refreshTimer = Timer.publish(every: 2.0, on: .main, in: .common).autoconnect()

    var body: some View {
        DisclosureGroup(isExpanded: $showDetails) {
            VStack(alignment: .leading, spacing: 6) {
                if let snap = snapshot {
                    routeLine(icon: "mic.fill", label: "Input", value: snap.inputRoute)
                    routeLine(icon: "speaker.wave.2.fill", label: "Output", value: snap.outputRoute)
                    routeLine(icon: "waveform", label: "Sample Rate",
                              value: String(format: "%.0f Hz", snap.sampleRateHz))
                    routeLine(icon: "rectangle.split.3x1", label: "Channels",
                              value: "\(snap.channelCount)")
                    routeLine(icon: "timer", label: "I/O Buffer",
                              value: String(format: "%.1f ms", snap.ioBufferDurationMs))
                    if let bt = snap.bluetoothProfile {
                        routeLine(icon: "antenna.radiowaves.left.and.right",
                                  label: "Bluetooth", value: bt)
                    }
                    routeLine(icon: "gear", label: "Category", value: snap.category)
                } else {
                    Text("Reading audio route…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        } label: {
            Label("Active Audio Route", systemImage: "wave.3.right")
        }
        .onAppear { refresh() }
        .onReceive(refreshTimer) { _ in refresh() }
    }

    private func refresh() {
        snapshot = viewModel.activeRouteSnapshot()
    }

    @ViewBuilder
    private func routeLine(icon: String, label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

/// iFLYTEK backend + hotword settings. Backend toggle decides
/// whether the iFLYTEK pipeline uses the new RTASR continuous-
/// streaming endpoint (recommended, default ON) or falls back to
/// IAT single-utterance (legacy, single-utterance, hits "invalid
/// handle" in continuous meetings).
private struct IFlytekHotwordSection: View {
    @State private var activeDomains: Set<IFlytekHotwordCatalog.Domain> = []
    @State private var useRTASR: Bool = IFlytekBackendSettings.useRTASR
    @State private var useOpenAIMT: Bool = HybridModeSettings.useOpenAIMT
    @State private var translateToGerman: Bool = HybridModeSettings.translateToGermanEnabled
    @State private var hybridAvailable: Bool = false
    /// Phase 5E — DeepSeek routing toggle. The actual key entry
    /// lives in Settings → AI Providers → DeepSeek (standard
    /// single-key flow); this section only mirrors the configured-
    /// or-not state so the toggle's caption can say "Active …"
    /// vs "ON but missing key …".
    @State private var useDeepSeek: Bool = HybridModeSettings.useDeepSeekForMT
    @State private var deepSeekKeyConfigured: Bool = false

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { useRTASR },
                set: { newValue in
                    useRTASR = newValue
                    IFlytekBackendSettings.useRTASR = newValue
                }
            )) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Use IST (Continuous Streaming)")
                        Text(useRTASR
                             ? "ist-api-sg · ZH-EN mixed mode · 5h sessions"
                             : "Legacy IAT · ~60s single utterance")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "infinity.circle.fill")
                        .foregroundStyle(useRTASR ? Color.green : Color.orange)
                }
            }

            // Restored Hybrid MT toggle — iFLYTEK STT + OpenAI
            // gpt-4o-mini translation. Only shown when both
            // credentials are configured. Default OFF; activating
            // routes per-segment text through OpenAI instead of
            // iFLYTEK's own xftrans (which is a separate Console
            // service that may not be activated for the user's
            // appid).
            if hybridAvailable {
                Toggle(isOn: Binding(
                    get: { useOpenAIMT },
                    set: { newValue in
                        useOpenAIMT = newValue
                        HybridModeSettings.useOpenAIMT = newValue
                    }
                )) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Translate via OpenAI gpt-4o-mini")
                            Text(useOpenAIMT
                                 ? "iFLYTEK STT → OpenAI MT · best EN quality"
                                 : "iFLYTEK STT → xftrans MT · needs Console activation")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "wand.and.rays")
                            .foregroundStyle(useOpenAIMT ? Color.purple : Color.secondary)
                    }
                }

                // Phase 2 — German column. Only meaningful when
                // OpenAI MT is also on, because the chained DE
                // call uses the English text as its input. We
                // gate the toggle behind `useOpenAIMT` and grey
                // it out with an explanatory caption otherwise,
                // so users discover the dependency instead of
                // hitting a silent no-op.
                Toggle(isOn: Binding(
                    get: { translateToGerman },
                    set: { newValue in
                        translateToGerman = newValue
                        HybridModeSettings.translateToGermanEnabled = newValue
                    }
                )) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Also translate to German")
                            Text(useOpenAIMT
                                 ? (translateToGerman
                                    ? "Chained EN→DE · gpt-4o-mini · ~+300 ms / segment"
                                    : "ZH/EN/DE 3-column meeting view")
                                 : "Requires \"Translate via OpenAI\" above")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "globe.europe.africa.fill")
                            .foregroundStyle(translateToGerman && useOpenAIMT
                                             ? Color.yellow
                                             : Color.secondary)
                    }
                }
                .disabled(!useOpenAIMT)

                // Phase 5E — DeepSeek as alternative MT provider.
                // Visible whenever Hybrid MT is on, even without a
                // DeepSeek key — switching ON without a key falls
                // back to OpenAI (the dispatcher checks both
                // credentials). Key field appears when the toggle
                // is on so the user can paste their key inline.
                Toggle(isOn: Binding(
                    get: { useDeepSeek },
                    set: { newValue in
                        useDeepSeek = newValue
                        HybridModeSettings.useDeepSeekForMT = newValue
                    }
                )) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Use DeepSeek instead of OpenAI")
                            Text(useDeepSeek
                                 ? (deepSeekKeyConfigured
                                    ? "Active · api.deepseek.com · no VPN needed"
                                    : "ON but missing key — falls back to OpenAI")
                                 : "OpenAI gpt-4o-mini (current)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "bolt.horizontal.fill")
                            .foregroundStyle(useDeepSeek && deepSeekKeyConfigured
                                             ? Color.cyan
                                             : Color.secondary)
                    }
                }
                .disabled(!useOpenAIMT)

                // Phase 5E refactor — key entry + fingerprint live
                // EXCLUSIVELY in Settings → AI Providers → DeepSeek.
                // Here we only show the routing toggle. The toggle's
                // own caption tells the user whether a key is
                // configured ("Active …" vs "ON but missing key …"),
                // so no separate status row is needed.
            }

            ForEach(IFlytekHotwordCatalog.Domain.allCases) { domain in
                Toggle(isOn: binding(for: domain)) {
                    Label(domain.displayName, systemImage: icon(for: domain))
                }
            }
        } header: {
            Text("iFLYTEK Backend & Hotwords")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("IST is iFLYTEK Global's continuous-streaming ASR. 5-hour session limit, Chinese-English mixed mode, HMAC-SHA256 signing. Replaces IAT's single-utterance protocol that hit code 10165 every ~15 s. If IST connect fails, the pipeline falls back to IAT for the session.")
                if hybridAvailable {
                    Text("Translate via OpenAI: skips iFLYTEK xftrans (which is a separate Console service requiring its own activation) and routes recognized Chinese text through OpenAI gpt-4o-mini instead. Strongly recommended for English business / technical output quality.")
                        .foregroundStyle(.secondary)
                }
                Text("Hotword domains for Business / Automotive / Power Electronics are saved but not yet active — iFLYTEK IAT requires a separate resource-upload flow that ships in a follow-up release.")
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            activeDomains = Set(IFlytekHotwordCatalog.currentActiveDomains())
            useRTASR = IFlytekBackendSettings.useRTASR
            useOpenAIMT = HybridModeSettings.useOpenAIMT
            translateToGerman = HybridModeSettings.translateToGermanEnabled
            hybridAvailable = HybridModeSettings.isAvailable
            useDeepSeek = HybridModeSettings.useDeepSeekForMT
            // Compute the fingerprint of whatever key is currently
            // stored — also flips `deepSeekKeyConfigured` correctly.
            refreshDeepSeekFingerprint()
        }
    }

    /// Refresh the local mirror of "is a DeepSeek key configured".
    /// The toggle's own caption (rendered above) uses this flag to
    /// distinguish "Active · api.deepseek.com · no VPN needed" from
    /// "ON but missing key — falls back to OpenAI", so the user
    /// still sees state without us duplicating the fingerprint.
    private func refreshDeepSeekFingerprint() {
        deepSeekKeyConfigured =
            (KeychainHelper.shared.getAPIKey(for: .deepSeek)?.isEmpty == false)
    }

    private func icon(for domain: IFlytekHotwordCatalog.Domain) -> String {
        switch domain {
        case .business:         return "briefcase"
        case .automotive:       return "car.fill"
        case .powerElectronics: return "bolt.fill"
        }
    }

    private func binding(for domain: IFlytekHotwordCatalog.Domain) -> Binding<Bool> {
        Binding(
            get: { activeDomains.contains(domain) },
            set: { isOn in
                if isOn { activeDomains.insert(domain) } else { activeDomains.remove(domain) }
                IFlytekHotwordCatalog.setActiveDomains(
                    IFlytekHotwordCatalog.Domain.allCases.filter { activeDomains.contains($0) }
                )
            }
        )
    }
}

private struct BackgroundSection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Section {
            Toggle(isOn: $viewModel.isBackgroundRunningEnabled) {
                Label("Continue in Background", systemImage: "moon.fill")
            }
        } header: {
            Text("Background")
        } footer: {
            Text(footerText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footerText: String {
        if viewModel.isBackgroundRunningEnabled {
            return "Translation will keep running when the app moves to the background or the screen locks. For unlimited background time, the project must have the \"Audio, AirPlay, and Picture in Picture\" Background Mode enabled in Xcode capabilities — without it, iOS will still suspend the app after ~30 seconds."
        } else {
            return "When the app moves to the background, translation pauses and the realtime session closes after a short grace period. The transcript is always saved. Turn this on to keep translating while you switch apps or lock the screen."
        }
    }
}

private struct RuntimeSection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        Section("Runtime") {
            LabeledContent("Screen awake", value: viewModel.recordingState == .recording ? "Active" : "Idle")
            LabeledContent("Microphone", value: viewModel.recordingState == .recording ? "Listening" : "Off")
        }
    }
}

private struct UsageSection: View {
    @ObservedObject var viewModel: TranslationViewModel

    var body: some View {
        // Top-level totals.
        Section {
            LabeledContent("Today", value: currency(viewModel.usageSummary.todayCost))
            LabeledContent("This month", value: currency(viewModel.usageSummary.monthlyCost))
            LabeledContent("Total estimate", value: currency(viewModel.usageSummary.totalCost))
            LabeledContent("Sessions", value: "\(viewModel.usageSummary.sessionCount)")
            LabeledContent("Recorded time", value: duration(viewModel.usageSummary.totalDuration))
        } header: {
            Text("API Usage & Costs")
        } footer: {
            Text("Local estimate based on session duration × per-provider rate. Actual provider invoices will differ — this is for relative budgeting.")
        }

        // Per-provider breakdown. Only render when at least one
        // session has been recorded, otherwise this section reads as
        // "where am I supposed to look?" with empty rows.
        if !viewModel.usageSummary.byProvider.isEmpty {
            Section {
                ForEach(viewModel.usageSummary.byProvider) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(group.providerLabel)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(currency(group.monthlyCost))
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(Constants.Colors.textPrimary)
                        }
                        HStack(spacing: 12) {
                            Text("\(group.sessionCount) sessions")
                            Text("·")
                            Text(duration(group.totalDuration))
                            Spacer()
                            Text("Today: \(currency(group.todayCost))")
                        }
                        .font(.caption)
                        .foregroundColor(Constants.Colors.textSecondary)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("By provider · this month")
            } footer: {
                Text("Providers sorted by current-month spend. Groq sub-modes (Fast / Quality) are tracked separately.")
            }
        }
    }

    private func currency(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.maximumFractionDigits = 4
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "$0.0000"
    }

    private func duration(_ value: TimeInterval) -> String {
        let hours = Int(value) / 3600
        let minutes = (Int(value) % 3600) / 60
        let seconds = Int(value) % 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m \(seconds)s"
        }
        return "\(seconds)s"
    }
}

private struct AudioRoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = UIColor(Constants.Colors.accent)
        picker.activeTintColor = UIColor(Constants.Colors.accent)
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - About screen (Section 10 — meets the spec's About requirement)

/// Minimal About page — version + privacy / terms links. Per the
/// Stabilization Phase 2 spec, Section 10. Privacy / Terms URLs are
/// placeholders that route through the system browser; replace with
/// the real URLs before App Store submission.
private struct AboutScreen: View {
    private var appVersion: String {
        let dict = Bundle.main.infoDictionary
        let short = dict?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = dict?["CFBundleVersion"] as? String ?? "0"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        Form {
            Section("Build") {
                LabeledContent("Version", value: appVersion)
                LabeledContent("Bundle", value: Bundle.main.bundleIdentifier ?? "—")
            }

            Section("Legal") {
                Link(destination: URL(string: "https://speechkey.app/privacy")!) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                Link(destination: URL(string: "https://speechkey.app/terms")!) {
                    Label("Terms of Service", systemImage: "doc.text")
                }
            }

            Section("Acknowledgements") {
                Text("SpeechKey is a thin client around the realtime APIs of OpenAI, Anthropic, Alibaba Qwen, iFLYTEK, Groq, ElevenLabs, and MiniMax. Your API keys live in the iOS Keychain — never on our servers.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Constants.Colors.background)
    }
}

// MARK: - Phase 8b — Onboarding debug

private struct OnboardingDebugSection: View {
    @AppStorage(OnboardingView.alwaysShowKey) private var alwaysShow: Bool = OnboardingView.alwaysShowDefault

    var body: some View {
        Section {
            Toggle(isOn: $alwaysShow) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Always show onboarding")
                        Text(alwaysShow
                             ? "On every cold launch — useful during testing."
                             : "Production behaviour: only on first launch.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: alwaysShow ? "questionmark.bubble.fill" : "questionmark.bubble")
                        .foregroundStyle(alwaysShow ? Color.orange : Color.secondary)
                }
            }
            Button {
                UserDefaults.standard.removeObject(forKey: OnboardingView.dismissedKey)
            } label: {
                Label("Reset onboarding dismissed flag", systemImage: "arrow.counterclockwise")
            }
        } header: {
            Text("Onboarding")
        } footer: {
            Text("Turn 'Always show' off before shipping. The reset button is a manual override that only matters when 'Always show' is off — clears the v3 dismissed flag so the next cold launch re-presents the flow.")
        }
    }
}
