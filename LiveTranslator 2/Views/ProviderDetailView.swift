import SwiftUI

/// Per-provider detail page — pushed from `ProviderListView` when the
/// user taps a row. Single-screen layout: header card → status → key
/// management → optional voice / mode → activation CTA → inline setup
/// guide. Replaces the legacy `ProviderDetailPanel` inline expander,
/// which used to compete for vertical space with every other provider
/// in the list.
struct ProviderDetailView: View {

    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel
    @Binding var keychainVersion: Int

    @State private var isPresentingSetupSheet = false
    /// Mirror of "are credentials configured?" so the view updates as
    /// soon as the sheet returns, not on the next keychainVersion tick.
    @State private var hasCredentials = false

    var body: some View {
        Form {
            headerSection
            statusSection
            apiKeySection
            if !provider.availableVoices.isEmpty {
                voiceSection
            }
            if provider.kind == .textPipeline {
                voiceEngineSection
            }
            if provider == .groq {
                groqModeSection
            }
            activationSection
            setupGuideSection
        }
        .navigationTitle(provider.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshHasCredentials() }
        .onChange(of: keychainVersion) { _, _ in
            refreshHasCredentials()
        }
        .sheet(isPresented: $isPresentingSetupSheet, onDismiss: {
            refreshHasCredentials()
        }) {
            ProviderSetupSheet(
                provider: provider,
                viewModel: viewModel,
                keychainVersion: $keychainVersion,
                isPresented: $isPresentingSetupSheet
            )
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(headerIconTint.opacity(0.18))
                            .frame(width: 54, height: 54)
                        Image(systemName: providerIconName(provider))
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundColor(headerIconTint)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(provider.displayName)
                            .font(.title3.weight(.bold))
                        Text(architectureLabel)
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }

                Text(provider.fullRoleDescription)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if !provider.tags.isEmpty {
                    TagChipRow(tags: provider.tags)
                }
            }
            .padding(.vertical, 6)
        }
    }

    private var headerIconTint: Color {
        if viewModel.activeProviderID == provider { return .green }
        if hasCredentials { return .blue }
        return .gray
    }

    private var architectureLabel: String {
        switch provider.kind {
        case .realtime:     return "Realtime WebSocket"
        case .textPipeline: return "Multi-stage pipeline (STT → MT → TTS)"
        case .voiceEngine:  return "Voice engine · TTS plugin (no translation)"
        case .mtEngine:     return "MT engine · translation plugin (text only)"
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        Section("Status") {
            HStack {
                Label(
                    isActive ? "Currently active" : "Inactive",
                    systemImage: isActive ? "checkmark.circle.fill" : "circle"
                )
                .foregroundColor(isActive ? .green : .secondary)
                Spacer()
                if isActive, let ms = viewModel.connectionHealth.latencyMs {
                    Text("\(ms) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private var isActive: Bool {
        viewModel.activeProviderID == provider
    }

    // MARK: - API Key

    private var apiKeySection: some View {
        Section {
            Button {
                isPresentingSetupSheet = true
            } label: {
                HStack {
                    Image(systemName: "key.fill")
                        .foregroundColor(.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasCredentials ? "API Key configured" : "Add API Key")
                            .foregroundColor(.primary)
                        Text(hasCredentials
                             ? "Tap to replace or remove"
                             : "Tap for instructions and to paste your key")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if hasCredentials {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    } else {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundColor(.orange)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } header: {
            Text("Credentials")
        } footer: {
            if provider == .iflytek {
                Text("iFLYTEK requires three values: AppID, APIKey, and APISecret — all from the global console (global.xfyun.cn).")
            } else if provider == .miniMax {
                Text("MiniMax requires an API Key (Bearer token) from platform.minimax.io. Group ID is optional — only fill it in if your account's dashboard exposes one (older accounts).")
            } else if provider == .openAI || provider == .openAITranscribe {
                Text("OpenAI Realtime and OpenAI Cheap share the same key. Saving one configures both.")
            } else {
                Text("Your key is stored in the iOS Keychain and never leaves your device, except to call \(provider.displayName).")
            }
        }
    }

    // MARK: - Voice

    private var voiceSection: some View {
        Section {
            ProviderVoiceRow(provider: provider, viewModel: viewModel)
        } header: {
            Text("Voice")
        } footer: {
            voiceFooter
        }
    }

    @ViewBuilder
    private var voiceFooter: some View {
        switch provider {
        case .openAI:
            Text("Voice used by the realtime translation service for spoken output.")
        case .openAITranscribe, .groq, .iflytek:
            Text("Spoken output uses iOS's built-in voices (based on the target language). The quality tier picked here is a hint to iOS.")
        case .qwen:
            Text("Cherry and Nofish work for all 10 audio output languages. The others are Chinese (or Cantonese) only.")
        case .elevenLabs:
            Text("Voice that will be used when ElevenLabs is selected as the TTS engine for a text-only translation provider.")
        case .miniMax:
            Text("Voice that will be used when MiniMax is selected as the TTS engine for a text-only translation provider. The voice name's language label is just the original recording style — MiniMax voices speak all 40+ supported languages internally.")
        default:
            EmptyView()
        }
    }

    // MARK: - Voice engine (per-provider TTS-source picker)

    /// Lets the user pick the spoken-output source for this text-only
    /// translation provider: the iOS built-in synthesizer, ElevenLabs,
    /// or MiniMax. Native-audio providers don't show this section
    /// (their model speaks itself); the global Settings → Audio
    /// toggle remains the master ON/OFF.
    ///
    /// Per-engine "needs key" suffix:
    ///   * ElevenLabs needs an API key
    ///   * MiniMax needs BOTH an API key AND a Group ID
    /// In either case the runtime falls back to iOS voice when
    /// credentials are missing, so the picker still shows the engine
    /// as selectable — we just annotate the missing piece so the
    /// user knows where to look.
    private var voiceEngineSection: some View {
        let hasElevenLabsKey = (KeychainHelper.shared.getAPIKey(for: .elevenLabs)?.isEmpty == false)
        let hasMiniMaxBundle = (KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil)
        let binding = Binding<VoicePreference>(
            get: { viewModel.providerVoicePreferences[provider.rawValue] ?? .iosVoice },
            set: { newValue in
                viewModel.providerVoicePreferences[provider.rawValue] = newValue
            }
        )
        return Section {
            Picker(selection: binding) {
                Text(VoicePreference.iosVoice.displayName).tag(VoicePreference.iosVoice)
                Text(VoicePreference.elevenLabs.displayName + (hasElevenLabsKey ? "" : " — needs key"))
                    .tag(VoicePreference.elevenLabs)
                Text(VoicePreference.miniMax.displayName + (hasMiniMaxBundle ? "" : " — needs key"))
                    .tag(VoicePreference.miniMax)
            } label: {
                Label("Voice", systemImage: "waveform")
            }
            .pickerStyle(.menu)
        } header: {
            Text("Voice engine")
        } footer: {
            voiceEngineFooter(
                hasElevenLabsKey: hasElevenLabsKey,
                hasMiniMaxBundle: hasMiniMaxBundle
            )
        }
    }

    /// Composes the right "what's missing / what to configure" footer
    /// based on which voice engines are unlocked. Kept inline because
    /// it's only used by `voiceEngineSection` and reads more clearly
    /// next to it.
    @ViewBuilder
    private func voiceEngineFooter(hasElevenLabsKey: Bool, hasMiniMaxBundle: Bool) -> some View {
        switch (hasElevenLabsKey, hasMiniMaxBundle) {
        case (true, true):
            Text("Pick which voice plays the translated text. The choice is remembered per translator — \(provider.displayName) can use a different engine than your other providers.")
        case (true, false):
            Text("Pick which voice plays the translated text. To unlock MiniMax, configure its API key under Settings → Speech Output → MiniMax (Group ID is optional).")
        case (false, true):
            Text("Pick which voice plays the translated text. To unlock ElevenLabs, configure its API key under Settings → Speech Output → ElevenLabs.")
        case (false, false):
            Text("Pick which voice plays the translated text. To unlock a premium engine, configure ElevenLabs or MiniMax under Settings → Speech Output.")
        }
    }

    // MARK: - Groq mode

    private var groqModeSection: some View {
        Section {
            GroqQualityModeRow(viewModel: viewModel)
        } header: {
            Text("Speed vs. quality")
        } footer: {
            Text("Fast & Cheap uses smaller models (Whisper-Turbo + Llama-8B-Instant). Higher Quality uses larger models at ~3× the cost.")
        }
    }

    // MARK: - Activation

    @ViewBuilder
    private var activationSection: some View {
        if provider.kind == .voiceEngine {
            // Voice engines (e.g. ElevenLabs) are TTS plugins, not
            // translators. Hide the Activate CTA — there's nothing to
            // activate. Show a plain "what this does" hint instead so
            // the user knows the key is being stored for the next
            // text-only translation session.
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: hasCredentials ? "checkmark.circle.fill" : "speaker.wave.3.fill")
                        .foregroundColor(hasCredentials ? .green : .purple)
                    Text(hasCredentials
                         ? "Key saved. \(provider.displayName) will be used as the voice for text-only translation providers (Groq, iFLYTEK, OpenAI Cheap) once the SpeechOutputService hookup ships."
                         : "Add an API key to enable \(provider.displayName) as a premium voice option for text-only translation providers.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
        } else if !isActive {
            Section {
                Button {
                    if hasCredentials {
                        viewModel.activeProviderID = provider
                    } else {
                        isPresentingSetupSheet = true
                    }
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: hasCredentials ? "play.circle.fill" : "key.fill")
                        Text(hasCredentials ? "Activate this provider" : "Add API key to activate")
                            .font(.body.weight(.semibold))
                        Spacer()
                    }
                    .foregroundColor(.white)
                    .padding(.vertical, 4)
                }
                .listRowBackground(hasCredentials ? Color.accentColor : Color.gray)
            }
        } else {
            Section {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Active provider — your translations are running through \(provider.displayName).")
                        .font(.subheadline)
                        .foregroundColor(.primary)
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Setup guide

    private var setupGuideSection: some View {
        Section {
            ProviderSetupGuide(provider: provider)
                .padding(.vertical, 4)
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
        } header: {
            Text("How to set up")
        }
    }

    // MARK: - Helpers

    private func refreshHasCredentials() {
        switch provider {
        case .iflytek:
            hasCredentials = KeychainHelper.shared.getIFlytekCredentialsBundle() != nil
        case .miniMax:
            hasCredentials = KeychainHelper.shared.getMiniMaxCredentialsBundle() != nil
        default:
            hasCredentials = KeychainHelper.shared.getAPIKey(for: provider) != nil
        }
    }
}

// MARK: - Per-provider full description

extension RealtimeProviderID {
    /// Multi-sentence description used inside the detail-view header.
    /// Free to be more discursive than `shortRoleDescription` since it
    /// has the whole card to itself.
    var fullRoleDescription: String {
        switch self {
        case .openAI:
            return "OpenAI's premium realtime translation endpoint. Streams a natural neural voice while transcribing. Best end-to-end quality, highest per-minute cost (~$0.30/min). Pick this for important meetings."
        case .openAITranscribe:
            return "A cost-saving alternative that uses the same OpenAI key. Audio is transcribed by gpt-4o-mini-transcribe, translated by gpt-4o-mini, then spoken back by iOS. Around 60× cheaper than the Realtime path, with ~1–2 s extra latency per utterance."
        case .anthropic:
            return "Planned text pipeline routing Claude's translation through Whisper STT and OpenAI TTS. Scaffolded — not yet active."
        case .gemini:
            return "Google Gemini Live realtime translation. Code is wired up; UI is hidden because the Google Cloud setup (API key restrictions, service account binding, billing project linkage) is too involved for casual users."
        case .iflytek:
            return "iFLYTEK's IAT speech recognition combined with their xftrans machine translation, then iOS voice for output. Particularly strong on Chinese and other Asian languages. Generous free quota; pay-as-you-go beyond."
        case .groq:
            return "Whisper for speech-to-text plus Llama for translation, both hosted on Groq's fast inference stack. Sub-second per-utterance latency, very low cost, output spoken back via iOS voices."
        case .qwen:
            return "Alibaba's Qwen3.5-LiveTranslate-Flash. One WebSocket handles speech in, translated text out, and synthesized audio out — with native voice cloning. ~3 s end-to-end latency, especially strong on East Asian languages."
        case .elevenLabs:
            return "Premium AI voice engine — not a translator. Once configured, ElevenLabs can replace the iOS system voice for the text-only translation providers (OpenAI Cheap, Groq, iFLYTEK), delivering noticeably more natural spoken output. Comes with one of the largest voice libraries on the market plus voice cloning. Free tier of ~10,000 chars/month is enough for everyday use."
        case .miniMax:
            return "Chinese-market alternative to ElevenLabs — not a translator. Once configured, MiniMax's T2A v2 voice engine can be picked as the spoken-output source for the text-only translation providers (OpenAI Cheap, Groq, iFLYTEK). 300+ system voices across 40+ languages, particularly strong on Mandarin and other Asian languages. Newer MiniMax accounts only need an API Key; the Group ID is optional and only appears on older dashboards."
        case .deepSeek:
            return "DeepSeek-V3 chat completion — used as an MT engine plugin inside the iFLYTEK Hybrid pipeline. Reachable from inside the Great Firewall without VPN, so it's the right choice when you're on a Chinese network and OpenAI calls keep timing out. Quality on ZH↔EN and ZH↔DE is on par with gpt-4o-mini for business / technical content. Save your DeepSeek API key here, then enable \"Use DeepSeek instead of OpenAI\" in General → iFLYTEK Backend to route the Hybrid MT pipeline through it."
        }
    }
}
