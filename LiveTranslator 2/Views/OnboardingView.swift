import SwiftUI

/// First-launch onboarding for SpeechKey.
///
/// Six-step guided flow (Stabilization Phase 2 spec, Section 1):
///   0. Welcome — title + subtitle + description + "Get Started" CTA
///      with a secondary "Try Demo Mode" link for users who want to
///      explore without committing to an API key.
///   1. Feature Overview — four highlight cards (Realtime / BYOK /
///      Transparent / Multi-Language).
///   2. Provider Setup — Recommended (OpenAI) + the rest. Anthropic
///      shown as "Coming Soon" because the realtime service for it
///      is scaffolded only. Tencent is intentionally omitted (no
///      implementation in the codebase).
///   3. API Key Setup — per-provider key entry with paste, show /
///      hide, and a live "Test Connection" probe that translates the
///      provider's auth response into a 🟢 Connected / 🟡 Limited /
///      🔴 Failed badge.
///   4. First Translation Defaults — auto-detect input, English
///      output, audio off, OpenAI as the active provider. Single
///      "Apply Defaults" button.
///   5. Done — quick recap and "Start translating" CTA.
///
/// Skip is always available from the top-right ✕. When dismissed the
/// flag persists in UserDefaults so onboarding never reappears.
struct OnboardingView: View {
    @ObservedObject var viewModel: TranslationViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var currentStep: Int = 0
    /// Result of the last connection probe, keyed by provider. The
    /// API-Key step reads this to render the 🟢/🟡/🔴 badge under
    /// each saved card.
    @State private var connectionResults: [RealtimeProviderID: OnboardingConnectionTester.Status] = [:]
    /// Per-provider "currently running test" flag. Drives the
    /// in-place spinner that replaces the "Test Connection" button
    /// label while the network request is in flight.
    @State private var inFlightTests: Set<RealtimeProviderID> = []

    /// Phase 7A — providers the user picked in the multi-pick
    /// step. Pre-seeded with OpenAI Cheap as the cheapest entry
    /// point so a user who blasts through without unchecking still
    /// ends up with one working provider. Becomes
    /// `UserEnabledProvidersStore` content on Done.
    @State private var selectedProviders: Set<RealtimeProviderID> = [.openAITranscribe]

    /// Key under which the onboarding-dismissed flag is stored.
    /// Bumped to v3 alongside the Phase 7A redesign so existing
    /// users see the new educational flow + provider multi-pick
    /// once.
    static let dismissedKey = "onboarding.dismissed.v3"

    /// Phase 8b — debug toggle. When `true`, the dismissed flag is
    /// ignored and the onboarding shows on every cold launch. Lets
    /// the user iterate on the flow without manually wiping
    /// UserDefaults. Default `true` during the Phase 7/8 testing
    /// window; the user flips it off via Settings → Diagnostics
    /// when they're done evaluating.
    static let alwaysShowKey = "onboarding.alwaysShow.debug"

    /// Default value the bootstrap reads on first launch — true so
    /// the user sees onboarding immediately after a fresh install
    /// during this iteration. Surfaced as a Settings toggle so it
    /// can be flipped without recompiling.
    static let alwaysShowDefault = true

    /// Bootstrap-facing helper. Returns `true` when the onboarding
    /// should appear, applying the alwaysShow override on top of
    /// the dismissed flag.
    @MainActor
    static func shouldPresentOnLaunch() -> Bool {
        // Seed the always-show default once. After the first read,
        // the user's explicit setting wins.
        if UserDefaults.standard.object(forKey: alwaysShowKey) == nil {
            UserDefaults.standard.set(alwaysShowDefault, forKey: alwaysShowKey)
        }
        if UserDefaults.standard.bool(forKey: alwaysShowKey) {
            return true
        }
        return !UserDefaults.standard.bool(forKey: dismissedKey)
    }

    /// Phase 7A — new step sequence (8 steps total):
    ///   0. Welcome
    ///   1. Feature Overview
    ///   2. How it works (pipeline visual)
    ///   3. Meeting-mode showcase (3-column ZH/EN/DE view)
    ///   4. Provider concept (Translator / Plugin / Voice Engine)
    ///   5. Provider multi-pick (Checkboxes)
    ///   6. API key entry (only for the selected providers)
    ///   7. Done — recap of what's configured
    private let totalSteps = 8

    var body: some View {
        NavigationStack {
            ZStack {
                Constants.Colors.background.ignoresSafeArea()

                TabView(selection: $currentStep) {
                    WelcomeStep(onTryDemoMode: enterDemoMode).tag(0)
                    FeatureOverviewStep().tag(1)
                    PipelineHowItWorksStep().tag(2)
                    MeetingShowcaseStep().tag(3)
                    ProviderConceptStep().tag(4)
                    ProviderMultiPickStep(selectedProviders: $selectedProviders).tag(5)
                    ApiKeyStep(
                        viewModel: viewModel,
                        connectionResults: $connectionResults,
                        inFlightTests: $inFlightTests,
                        selectedProviders: selectedProviders
                    ).tag(6)
                    DoneStep(selectedProviders: selectedProviders).tag(7)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(.easeInOut(duration: 0.25), value: currentStep)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                navigationBar
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        markDismissed()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundColor(Constants.Colors.textSecondary)
                    }
                    .accessibilityLabel("Skip onboarding")
                    .accessibilityHint("Closes the welcome flow. You can finish setup later from Settings → AI Providers.")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .tint(Constants.Colors.accent)
    }

    // MARK: - Bottom navigation

    private var navigationBar: some View {
        VStack(spacing: 14) {
            // Dot indicator — one dot per step, accent for current.
            HStack(spacing: 8) {
                ForEach(0..<totalSteps, id: \.self) { index in
                    Circle()
                        .fill(index == currentStep
                              ? Constants.Colors.accent
                              : Constants.Colors.textSecondary.opacity(0.35))
                        .frame(width: 8, height: 8)
                }
            }

            HStack(spacing: 12) {
                // Back — hidden on step 0, placeholder kept so Next
                // stays in the same place visually.
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        currentStep = max(0, currentStep - 1)
                    }
                } label: {
                    Text("Back")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .foregroundColor(Constants.Colors.textPrimary)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Constants.Colors.cardBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                        )
                }
                .opacity(currentStep == 0 ? 0 : 1)
                .disabled(currentStep == 0)

                Button {
                    if currentStep == totalSteps - 1 {
                        markDismissed()
                        dismiss()
                    } else {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            currentStep += 1
                        }
                    }
                } label: {
                    Text(primaryCTALabel)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .foregroundColor(.white)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(currentStep == 5 && selectedProviders.isEmpty
                                      ? Constants.Colors.accent.opacity(0.4)
                                      : Constants.Colors.accent)
                        )
                }
                .disabled(currentStep == 5 && selectedProviders.isEmpty)
            }
            .padding(.horizontal, 20)

            if currentStep < totalSteps - 1 {
                Button {
                    markDismissed()
                    dismiss()
                } label: {
                    Text("Skip for now — set up later in Settings")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(Constants.Colors.textSecondary)
                        .underline()
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Closes the welcome flow. You can finish setup later from Settings → AI Providers.")
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 12)
        .background(Constants.Colors.background.opacity(0.98))
    }

    /// Per-step copy for the primary forward button. The provider-
    /// pick step's CTA is enabled only when the user has selected
    /// at least one provider (the back-pressure that prevents an
    /// empty configuration).
    private var primaryCTALabel: String {
        switch currentStep {
        case 0:                  return "Get Started"
        case 5:                  return selectedProviders.isEmpty ? "Pick at least one" : "Continue"
        case totalSteps - 1:     return "Start translating"
        default:                 return "Next"
        }
    }

    /// Phase 7A — write the multi-pick selection to the
    /// `UserEnabledProvidersStore` so the AI Providers list shows
    /// exactly the providers the user opted into. Idempotent: re-
    /// dismissing onboarding never narrows the set, only ever
    /// widens it.
    private func markDismissed() {
        UserDefaults.standard.set(true, forKey: Self.dismissedKey)
        UserEnabledProvidersStore.shared.enable(all: selectedProviders)
    }

    /// "Try Demo Mode" handler. Activates the read-only demo flag
    /// in the view model + marks onboarding dismissed so the user
    /// lands directly on the main view with a static sample
    /// conversation. The actual demo-data rendering in
    /// `TranslationView` is wired in a separate step.
    private func enterDemoMode() {
        viewModel.isDemoModeActive = true
        markDismissed()
        dismiss()
    }
}

// MARK: - Step 0: Welcome

/// Spec text:
///   Title:    SpeechKey
///   Subtitle: Realtime Translation. Your API. Your Control.
///   Body:     Translate conversations in real time using your own
///             AI providers. No subscriptions. No hidden costs.
///   CTA:      Get Started
///
/// We add a secondary "Try Demo Mode" link below the body — explicitly
/// in the spec as Section 1.6 and reachable from first launch without
/// having to walk the whole flow.
private struct WelcomeStep: View {
    let onTryDemoMode: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                Spacer().frame(height: 12)

                ZStack {
                    Circle()
                        .fill(Constants.Colors.accent.opacity(0.18))
                        .frame(width: 132, height: 132)
                    Circle()
                        .stroke(Constants.Colors.accent.opacity(0.45), lineWidth: 2)
                        .frame(width: 152, height: 152)
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 64, weight: .semibold))
                        .foregroundColor(Constants.Colors.accent)
                }

                VStack(spacing: 12) {
                    Text("SpeechKey")
                        .font(.system(size: 38, weight: .bold))
                        .foregroundColor(Constants.Colors.textPrimary)

                    Text("Realtime Translation.\nYour API. Your Control.")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(Constants.Colors.textPrimary.opacity(0.92))
                        .multilineTextAlignment(.center)

                    Text("Translate conversations in real time using your own AI providers. No subscriptions. No hidden costs.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 18)
                }

                Button {
                    onTryDemoMode()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.rectangle.fill")
                        Text("Try Demo Mode")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Constants.Colors.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        Capsule().fill(Constants.Colors.accent.opacity(0.12))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint("Explore the app with a static sample conversation. No API key required.")

                Spacer().frame(height: 28)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
        }
    }
}

// MARK: - Step 1: Feature Overview

/// Four-card highlight grid — the spec's Section 1.2.
private struct FeatureOverviewStep: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer().frame(height: 12)

                VStack(spacing: 10) {
                    Text("What you get")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text("A focused realtime translator that respects your wallet, your data, and your provider choice.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                VStack(spacing: 14) {
                    FeatureRow(
                        icon: "mic.fill",
                        title: "Realtime Translation",
                        subtitle: "Sub-second latency from spoken input to translated text and optional voice output."
                    )
                    FeatureRow(
                        icon: "key.fill",
                        title: "Bring Your Own API Key",
                        subtitle: "OpenAI, Anthropic, Alibaba Qwen, iFLYTEK — your key, stored in the iOS Keychain, never on our servers."
                    )
                    FeatureRow(
                        icon: "eurosign.circle.fill",
                        title: "Transparent Costs",
                        subtitle: "You pay your provider per minute or per character. No SpeechKey subscription, no markup."
                    )
                    FeatureRow(
                        icon: "globe",
                        title: "Multi-Language Support",
                        subtitle: "30+ source languages auto-detected. Translate into English, German, Mandarin, Spanish, French, and more."
                    )
                }
                .padding(.horizontal, 22)

                Spacer().frame(height: 24)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
        }
    }
}

// MARK: - Step 2: Provider Overview

/// High-level "here are the providers you can pick from" page.
/// Visual chips with the recommended option flagged. Real per-provider
/// API-key entry happens on the next step.
private struct ProviderOverviewStep: View {
    /// Anthropic + Gemini are scaffolded but not active. We list
    /// Anthropic as "Coming Soon" per the spec; Gemini stays
    /// hidden because the Google Cloud setup is too involved.
    /// Tencent is omitted — no implementation exists.
    private struct ProviderChipItem {
        let id: String
        let display: String
        let badge: String?
        let tagline: String
        let icon: String
    }
    private let translators: [ProviderChipItem] = [
        .init(id: "openAI",   display: "OpenAI",       badge: "Recommended", tagline: "Realtime translation with native voice output.", icon: "bolt.fill"),
        .init(id: "anthropic", display: "Anthropic",   badge: "Coming Soon", tagline: "Claude-powered text pipeline.", icon: "brain"),
        .init(id: "qwen",     display: "Alibaba Qwen", badge: nil,           tagline: "Strong on East Asian languages. Voice cloning.", icon: "waveform.and.person.filled"),
        .init(id: "iflytek",  display: "iFLYTEK",      badge: nil,           tagline: "China-friendly. Generous free tier.", icon: "globe.asia.australia.fill")
    ]
    private let voiceEngines: [ProviderChipItem] = [
        .init(id: "elevenLabs", display: "ElevenLabs", badge: nil, tagline: "Premium AI voices.", icon: "speaker.wave.3.fill"),
        .init(id: "miniMax",    display: "MiniMax",    badge: nil, tagline: "China-friendly TTS alternative.", icon: "speaker.wave.2.bubble.left.fill")
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer().frame(height: 12)

                VStack(spacing: 10) {
                    Text("Pick a provider")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text("Anyone of these works on its own. The next step is pasting your key — you can configure multiple providers and switch any time.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                VStack(alignment: .leading, spacing: 12) {
                    sectionHeader("Translators")
                    ForEach(translators, id: \.id) { item in
                        providerChip(item)
                    }
                }
                .padding(.horizontal, 22)

                VStack(alignment: .leading, spacing: 12) {
                    sectionHeader("Speech Output (optional)")
                    Text("TTS plugins that play translated text in a high-quality neural voice. Configure later if you don't need spoken output yet.")
                        .font(.caption)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .padding(.bottom, 4)
                    ForEach(voiceEngines, id: \.id) { item in
                        providerChip(item)
                    }
                }
                .padding(.horizontal, 22)

                Spacer().frame(height: 24)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption.weight(.bold))
            .foregroundColor(Constants.Colors.textSecondary)
            .tracking(0.6)
    }

    private func providerChip(_ item: ProviderChipItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Constants.Colors.accent.opacity(0.16))
                    .frame(width: 36, height: 36)
                Image(systemName: item.icon)
                    .font(.callout.weight(.semibold))
                    .foregroundColor(Constants.Colors.accent)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.display)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    if let badge = item.badge {
                        Text(badge)
                            .font(.caption2.weight(.bold))
                            .foregroundColor(badge == "Coming Soon" ? Constants.Colors.textSecondary : .white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(badge == "Coming Soon"
                                               ? Constants.Colors.cardBackground
                                               : Constants.Colors.accent)
                            )
                    }
                }
                Text(item.tagline)
                    .font(.footnote)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(14)
        .opacity(item.badge == "Coming Soon" ? 0.65 : 1.0)
    }
}

// MARK: - Step 3: API Key entry with Test Connection

/// Per-provider cards with paste + show/hide + Test Connection. The
/// list reuses the same `isVisibleInUI` filter the Settings → AI
/// Providers section uses, so any newly-added provider gets a card
/// automatically.
private struct ApiKeyStep: View {
    @ObservedObject var viewModel: TranslationViewModel
    @Binding var connectionResults: [RealtimeProviderID: OnboardingConnectionTester.Status]
    @Binding var inFlightTests: Set<RealtimeProviderID>
    /// Phase 7A — only iterate through the providers the user
    /// picked in the multi-pick step. Translators first, then MT
    /// plugins, then voice engines — same grouping as the AI
    /// Providers list, so the mental model stays consistent.
    let selectedProviders: Set<RealtimeProviderID>

    private var onboardingProviders: [RealtimeProviderID] {
        let selected = RealtimeProviderID.allCases.filter { selectedProviders.contains($0) }
        let translators = selected.filter { $0.kind == .realtime || $0.kind == .textPipeline }
        let mtPlugins   = selected.filter { $0.kind == .mtEngine }
        let voiceEngines = selected.filter { $0.kind == .voiceEngine }
        return translators + mtPlugins + voiceEngines
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    Text("Add your API keys")
                        .font(.title2.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(onboardingProviders.count == 1
                         ? "Paste your key below. Test Connection verifies it before you continue. You can skip any provider and add the key later from Settings."
                         : "You picked \(onboardingProviders.count) providers. Paste each key below and use Test Connection to verify. Skip any you don't have a key for yet — you can add them later from Settings.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 4)

                ForEach(onboardingProviders, id: \.self) { provider in
                    OnboardingProviderCard(
                        provider: provider,
                        viewModel: viewModel,
                        connectionStatus: connectionResults[provider],
                        isTesting: inFlightTests.contains(provider),
                        onTestConnection: { credentials in
                            runTest(provider: provider, credentials: credentials)
                        }
                    )
                }

                Spacer().frame(height: 8)
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
        }
    }

    /// Kick off an async connection probe and route the result back
    /// into the parent's `@State` dictionary. Idempotent — the spinner
    /// flag is cleared in `defer` so cancellation or thrown errors
    /// can't leave the UI stuck on "Testing…".
    private func runTest(provider: RealtimeProviderID, credentials: [String: String]) {
        inFlightTests.insert(provider)
        Task { @MainActor in
            defer { inFlightTests.remove(provider) }
            let result = await OnboardingConnectionTester.test(
                provider: provider,
                credentials: credentials
            )
            connectionResults[provider] = result
        }
    }
}

// MARK: - Step 4: First Translation Defaults

/// Read-only summary of the recommended starting configuration plus
/// an "Apply Defaults" button that one-shots it. Matches Section 1.5.
private struct FirstTranslationStep: View {
    @ObservedObject var viewModel: TranslationViewModel
    @State private var applied: Bool = false

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer().frame(height: 12)

                ZStack {
                    RoundedRectangle(cornerRadius: 28)
                        .fill(Constants.Colors.accent.opacity(0.16))
                        .frame(width: 110, height: 110)
                    Image(systemName: "checklist")
                        .font(.system(size: 52, weight: .semibold))
                        .foregroundColor(Constants.Colors.accent)
                }

                VStack(spacing: 10) {
                    Text("Ready in seconds")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text("These defaults work for most first-time users. You can change everything later from Settings.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                VStack(spacing: 12) {
                    defaultRow(icon: "globe", title: "Input language", value: "Auto Detect")
                    defaultRow(icon: "text.bubble.fill", title: "Output language", value: "English")
                    defaultRow(icon: "speaker.slash.fill", title: "Audio", value: "Disabled (connect headphones to enable)")
                    defaultRow(icon: "bolt.fill", title: "Provider", value: "OpenAI Realtime")
                }
                .padding(.horizontal, 22)

                Button {
                    viewModel.applyFirstTranslationDefaults()
                    withAnimation(.easeInOut(duration: 0.22)) {
                        applied = true
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: applied ? "checkmark.circle.fill" : "wand.and.stars")
                        Text(applied ? "Defaults applied" : "Apply Defaults")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(applied ? Color.green : Constants.Colors.accent)
                    )
                }
                .buttonStyle(.plain)
                .disabled(applied)

                Spacer().frame(height: 28)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
        }
    }

    private func defaultRow(icon: String, title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.callout.weight(.semibold))
                .foregroundColor(Constants.Colors.accent)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Constants.Colors.textSecondary)
                    .tracking(0.6)
                Text(value)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(Constants.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(12)
    }
}

// MARK: - Step 5: Done

private struct DoneStep: View {
    /// Phase 7A — show the user what they configured so they
    /// don't wonder "wait, did anything actually get saved?"
    let selectedProviders: Set<RealtimeProviderID>

    private var configuredCount: Int { selectedProviders.count }
    private var configuredList: String {
        RealtimeProviderID.allCases
            .filter { selectedProviders.contains($0) }
            .map(\.displayName)
            .joined(separator: ", ")
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                Spacer().frame(height: 12)

                ZStack {
                    Circle()
                        .fill(Color.green.opacity(0.18))
                        .frame(width: 132, height: 132)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 70, weight: .semibold))
                        .foregroundColor(.green)
                }

                VStack(spacing: 10) {
                    Text("You're ready")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text(configuredCount == 0
                         ? "No providers configured yet. Tap Start to land on the main screen — you can add a provider any time from Settings → AI Providers."
                         : "You configured \(configuredCount) provider\(configuredCount == 1 ? "" : "s"): \(configuredList). Tap Start to translate.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                VStack(alignment: .leading, spacing: 12) {
                    SetupStepRow(
                        number: 1,
                        title: "Tap Start",
                        subtitle: "Bottom of the main screen. Speak — the translation shows up live."
                    )
                    SetupStepRow(
                        number: 2,
                        title: "Add more providers any time",
                        subtitle: "Settings → AI Providers → + Add. Pick from the rest of the catalog."
                    )
                    SetupStepRow(
                        number: 3,
                        title: "Layer on premium voices (optional)",
                        subtitle: "ElevenLabs or MiniMax replace the iOS voice for text-only translators."
                    )
                }
                .padding(.horizontal, 22)

                Spacer().frame(height: 24)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
        }
    }
}

// MARK: - Reusable rows

/// Icon + title + subtitle, used in steps 1 and 4. `subtitle` is the
/// secondary line; the field is NOT named `body` because that
/// collides with the SwiftUI View-protocol's `body` computed property.
private struct FeatureRow: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(Constants.Colors.accent.opacity(0.16))
                    .frame(width: 40, height: 40)
                Image(systemName: icon)
                    .font(.callout.weight(.semibold))
                    .foregroundColor(Constants.Colors.accent)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }
}

/// Numbered step row used in the final "Done" page.
private struct SetupStepRow: View {
    let number: Int
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(Constants.Colors.accent)
                    .frame(width: 36, height: 36)
                Text("\(number)")
                    .font(.headline.weight(.bold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(16)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(14)
    }
}

// MARK: - Provider card (now with optional Test Connection feedback)

/// One scrollable card per provider. Holds the setup guide + the
/// matching key entry form + the 🟢/🟡/🔴 connection status badge.
private struct OnboardingProviderCard: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel
    let connectionStatus: OnboardingConnectionTester.Status?
    let isTesting: Bool
    /// Closure invoked by the inner form when the user taps "Test
    /// Connection". The form passes the credentials it collected; we
    /// hand them up to the step view which owns the result state.
    let onTestConnection: ([String: String]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ProviderSetupGuide(provider: provider)

            Divider()
                .background(Constants.Colors.cardBorder)

            keyEntryForm

            connectionBadge
        }
        .padding(18)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(16)
    }

    @ViewBuilder
    private var keyEntryForm: some View {
        if provider == .iflytek {
            IFlytekOnboardingKeyForm(
                viewModel: viewModel,
                isTesting: isTesting,
                onTestConnection: onTestConnection
            )
        } else {
            SingleKeyOnboardingForm(
                provider: provider,
                viewModel: viewModel,
                isTesting: isTesting,
                onTestConnection: onTestConnection
            )
        }
    }

    @ViewBuilder
    private var connectionBadge: some View {
        if let status = connectionStatus {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: status.iconName)
                    .foregroundColor(status.tintColor)
                Text(status.headline)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(status.tintColor)
                Text(status.message)
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(status.tintColor.opacity(0.12))
            .cornerRadius(10)
        }
    }
}

// MARK: - Single-key form (OpenAI, Groq, Anthropic, Qwen, ElevenLabs, MiniMax)

private struct SingleKeyOnboardingForm: View {
    let provider: RealtimeProviderID
    @ObservedObject var viewModel: TranslationViewModel
    let isTesting: Bool
    let onTestConnection: ([String: String]) -> Void

    @State private var key: String = ""
    /// MiniMax accepts an optional Group ID alongside the API key.
    /// For every other single-key provider the field is hidden.
    @State private var miniMaxGroupID: String = ""
    @State private var showKey: Bool = false
    @State private var savedFlash: Bool = false

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !trimmedKey.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Paste your API key")
                .font(.caption.weight(.semibold))
                .foregroundColor(Constants.Colors.textPrimary)
                .tracking(0.6)

            HStack(spacing: 6) {
                Group {
                    if showKey {
                        TextField("sk-…", text: $key)
                    } else {
                        SecureField("sk-…", text: $key)
                    }
                }
                .textContentType(.password)
                .autocorrectionDisabled()
                .autocapitalization(.none)
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Constants.Colors.background)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                )

                Button {
                    showKey.toggle()
                } label: {
                    Image(systemName: showKey ? "eye.slash.fill" : "eye.fill")
                        .font(.callout)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .padding(10)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showKey ? "Hide key" : "Show key")
            }

            if provider == .miniMax {
                Text("Group ID (optional)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                    .tracking(0.6)
                TextField("Leave blank if your dashboard doesn't show one", text: $miniMaxGroupID)
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    .autocapitalization(.none)
                    .padding(.vertical, 12)
                    .padding(.horizontal, 14)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Constants.Colors.background)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                    )
            }

            HStack(spacing: 10) {
                Button {
                    saveKey()
                } label: {
                    HStack {
                        if savedFlash {
                            Image(systemName: "checkmark.circle.fill")
                            Text("Saved")
                        } else {
                            Image(systemName: "lock.fill")
                            Text("Save")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundColor(.white)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(savedFlash ? Color.green : Constants.Colors.accent)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSave)

                Button {
                    var credentials: [String: String] = ["apiKey": trimmedKey]
                    if provider == .miniMax {
                        credentials["groupID"] = miniMaxGroupID.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    onTestConnection(credentials)
                } label: {
                    HStack {
                        if isTesting {
                            ProgressView()
                                .scaleEffect(0.8)
                                .tint(Constants.Colors.accent)
                            Text("Testing…")
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                            Text("Test")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundColor(Constants.Colors.accent)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Constants.Colors.accent, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSave || isTesting)
            }

            Text("Stored in the iOS Keychain on this device only. Never sent to our servers — SpeechKey has no server.")
                .font(.caption2)
                .foregroundColor(Constants.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func saveKey() {
        let trimmed = trimmedKey
        guard !trimmed.isEmpty else { return }
        if provider == .miniMax {
            let group = miniMaxGroupID.trimmingCharacters(in: .whitespacesAndNewlines)
            viewModel.configureMiniMaxCredentials(apiKey: trimmed, groupID: group.isEmpty ? nil : group)
        } else {
            KeychainHelper.shared.saveAPIKey(trimmed, for: provider)
            viewModel.configureProviderKey(trimmed, for: provider)
        }
        withAnimation { savedFlash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation { savedFlash = false }
        }
    }
}

// MARK: - iFLYTEK 3-credential form

private struct IFlytekOnboardingKeyForm: View {
    @ObservedObject var viewModel: TranslationViewModel
    let isTesting: Bool
    let onTestConnection: ([String: String]) -> Void

    @State private var appID: String = ""
    @State private var apiKey: String = ""
    @State private var apiSecret: String = ""
    @State private var savedFlash: Bool = false

    private var canSave: Bool {
        !appID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !apiSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter your three iFLYTEK credentials")
                .font(.caption.weight(.semibold))
                .foregroundColor(Constants.Colors.textPrimary)
                .tracking(0.6)

            credentialField(label: "AppID",     text: $appID,    placeholder: "12345abc",       secure: false)
            credentialField(label: "APIKey",    text: $apiKey,   placeholder: "Your APIKey",    secure: true)
            credentialField(label: "APISecret", text: $apiSecret, placeholder: "Your APISecret", secure: true)

            HStack(spacing: 10) {
                Button {
                    viewModel.configureIFlytekCredentials(
                        appID: appID.trimmingCharacters(in: .whitespacesAndNewlines),
                        apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                        apiSecret: apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    withAnimation { savedFlash = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                        withAnimation { savedFlash = false }
                    }
                } label: {
                    HStack {
                        if savedFlash {
                            Image(systemName: "checkmark.circle.fill")
                            Text("Saved")
                        } else {
                            Image(systemName: "lock.fill")
                            Text("Save")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundColor(.white)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(savedFlash ? Color.green : Constants.Colors.accent)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSave)

                Button {
                    onTestConnection([
                        "appID": appID.trimmingCharacters(in: .whitespacesAndNewlines),
                        "apiKey": apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                        "apiSecret": apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    ])
                } label: {
                    HStack {
                        if isTesting {
                            ProgressView().scaleEffect(0.8).tint(Constants.Colors.accent)
                            Text("Checking…")
                        } else {
                            Image(systemName: "checkmark.shield")
                            Text("Verify")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundColor(Constants.Colors.accent)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Constants.Colors.accent, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSave || isTesting)
            }

            Text("All three values are stored separately in the iOS Keychain on this device. iFLYTEK uses signed WebSocket handshake — the live check runs on your first translation.")
                .font(.caption2)
                .foregroundColor(Constants.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func credentialField(label: String, text: Binding<String>, placeholder: String, secure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundColor(Constants.Colors.textSecondary)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                        .textContentType(.password)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .autocorrectionDisabled()
            .autocapitalization(.none)
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Constants.Colors.background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Constants.Colors.cardBorder, lineWidth: 1)
            )
        }
    }
}

// MARK: - Connection-status presentation helpers

private extension OnboardingConnectionTester.Status {
    var iconName: String {
        switch self {
        case .connected:  return "checkmark.circle.fill"
        case .limited:    return "exclamationmark.triangle.fill"
        case .failed:     return "xmark.octagon.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .connected:  return .green
        case .limited:    return .orange
        case .failed:     return .red
        }
    }

    var headline: String {
        switch self {
        case .connected:  return "Connected"
        case .limited:    return "Limited"
        case .failed:     return "Failed"
        }
    }

    var message: String {
        switch self {
        case .connected(let detail): return detail ?? "Key accepted."
        case .limited(let reason):   return reason
        case .failed(let reason):    return reason
        }
    }
}

// MARK: - Phase 7A: Educational steps

/// Step 2 — Pipeline visualization. Five-icon row showing
/// `Mic → STT → MT → TTS → Speaker` with a brief explainer per
/// stage. Helps users understand WHY they need a provider key
/// (and which kind of provider does which job) before we ask
/// them to pick one.
private struct PipelineHowItWorksStep: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer().frame(height: 12)

                VStack(spacing: 10) {
                    Text("How translation works")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text("Behind every translation, four stages run in sequence. SpeechKey wires them together — you pick which AI handles each one.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                // Pipeline visual — vertical stack on iPhone, with
                // arrows pointing downward between stages so the
                // flow reads top-to-bottom like a recipe.
                VStack(alignment: .leading, spacing: 0) {
                    OnboardingPipelineStage(
                        icon: "mic.fill",
                        title: "Your voice",
                        subtitle: "Captured by the iPhone microphone (AirPods or built-in mic both work)."
                    )
                    PipelineArrow()
                    OnboardingPipelineStage(
                        icon: "waveform",
                        title: "Speech-to-Text (STT)",
                        subtitle: "Audio → text. Picks the spoken language automatically. iFLYTEK shines on Chinese; OpenAI handles everything."
                    )
                    PipelineArrow()
                    OnboardingPipelineStage(
                        icon: "globe",
                        title: "Translation (MT)",
                        subtitle: "Source text → target language. OpenAI gpt-4o-mini is the cheap default; DeepSeek is a China-friendly alternative."
                    )
                    PipelineArrow()
                    OnboardingPipelineStage(
                        icon: "speaker.wave.2.fill",
                        title: "Text-to-Speech (TTS)",
                        subtitle: "Translated text → spoken audio. iOS Voice is free; ElevenLabs and MiniMax sound more natural."
                    )
                    PipelineArrow()
                    OnboardingPipelineStage(
                        icon: "headphones",
                        title: "Your headphones / speaker",
                        subtitle: "Audio lands in real time — typically 1–2 seconds end-to-end."
                    )
                }
                .padding(.horizontal, 22)

                Spacer().frame(height: 16)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct OnboardingPipelineStage: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(Constants.Colors.accent.opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: icon)
                    .font(.body.weight(.semibold))
                    .foregroundColor(Constants.Colors.accent)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

private struct PipelineArrow: View {
    var body: some View {
        Image(systemName: "arrow.down")
            .font(.caption2.weight(.bold))
            .foregroundColor(Constants.Colors.accent.opacity(0.5))
            .padding(.leading, 18)
            .padding(.vertical, 2)
    }
}

// MARK: - Step 3 — Meeting Mode Showcase

/// Visual mock of the 3-column meeting view (ZH / EN / DE). Shows
/// the user what they get when they speak Chinese in a multilingual
/// business meeting — the headline differentiator of SpeechKey.
private struct MeetingShowcaseStep: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer().frame(height: 12)

                VStack(spacing: 10) {
                    Text("Meeting Mode")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text("In a Chinese business meeting, see source + English + German side-by-side. Each column scrolls independently — Chinese speakers and non-speakers follow at their own pace.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                // 3-column mock. Compact heights so the whole thing
                // fits in the typical onboarding viewport without
                // requiring much scroll on iPhone Pro / Plus sizes.
                HStack(alignment: .top, spacing: 8) {
                    MockColumn(
                        flag: "🇨🇳",
                        label: "中文",
                        accent: .red,
                        lines: [
                            "我们今天讨论汽车电子的供应链。",
                            "请提供IGBT模块的报价。"
                        ]
                    )
                    MockColumn(
                        flag: "🇬🇧",
                        label: "English",
                        accent: .blue,
                        lines: [
                            "Let's discuss the automotive electronics supply chain today.",
                            "Please provide a quote for the IGBT module."
                        ]
                    )
                    MockColumn(
                        flag: "🇩🇪",
                        label: "Deutsch",
                        accent: .yellow,
                        lines: [
                            "Lass uns heute über die Lieferkette der Automobilelektronik sprechen.",
                            "Bitte ein Angebot für das IGBT-Modul."
                        ]
                    )
                }
                .padding(.horizontal, 12)

                Text("Switch to single-column on phone, side-by-side on iPad and landscape.")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 4)

                Spacer().frame(height: 18)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct MockColumn: View {
    let flag: String
    let label: String
    let accent: Color
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(flag).font(.caption)
                Text(label.uppercased())
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(accent)
            }
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(.caption2)
                    .foregroundColor(Constants.Colors.textPrimary)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Constants.Colors.cardBackground)
                    )
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(.systemBackground).opacity(0.4))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(accent.opacity(0.25), lineWidth: 1)
        )
    }
}

// MARK: - Step 4 — Provider concept

/// Explains the three categories the user will see in the next
/// step: Language Models (full translators), Translation Plugins
/// (MT-only drop-ins), Voice Engines (TTS-only). Without this,
/// the multi-pick step is confusing because everything looks like
/// "another AI" — these labels tell users WHICH AIs they actually
/// need vs. what's a nice-to-have.
private struct ProviderConceptStep: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer().frame(height: 12)

                VStack(spacing: 10) {
                    Text("Three kinds of providers")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text("You need at least one Language Model. The other two categories are optional add-ons.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                VStack(spacing: 14) {
                    ProviderCategoryCard(
                        icon: "bolt.fill",
                        accent: .blue,
                        title: "Language Models",
                        subtitle: "Full translators — STT + MT + TTS in one pipeline. Pick one to make it the active provider.",
                        examples: "OpenAI, OpenAI Cheap, iFLYTEK Live, Groq, Qwen",
                        required: "Pick at least one"
                    )
                    ProviderCategoryCard(
                        icon: "bolt.horizontal.fill",
                        accent: .cyan,
                        title: "Translation Plugins",
                        subtitle: "MT engines that replace the translation step inside a Language Model. Useful when the headline provider's translator isn't ideal for your language pair.",
                        examples: "DeepSeek (China-friendly, no VPN)",
                        required: "Optional"
                    )
                    ProviderCategoryCard(
                        icon: "speaker.wave.3.fill",
                        accent: .purple,
                        title: "Speech Output",
                        subtitle: "Voice engines that replace the iOS system voice. Make Speech Output sound natural — especially in Chinese.",
                        examples: "ElevenLabs, MiniMax",
                        required: "Optional"
                    )
                }
                .padding(.horizontal, 20)

                Spacer().frame(height: 18)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct ProviderCategoryCard: View {
    let icon: String
    let accent: Color
    let title: String
    let subtitle: String
    let examples: String
    let required: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.18))
                        .frame(width: 40, height: 40)
                    Image(systemName: icon)
                        .font(.callout.weight(.semibold))
                        .foregroundColor(accent)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text(required)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(accent)
                        .tracking(0.4)
                }
                Spacer(minLength: 0)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundColor(Constants.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(examples)
                .font(.caption2)
                .foregroundColor(Constants.Colors.textSecondary.opacity(0.85))
                .italic()
        }
        .padding(14)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(12)
    }
}

// MARK: - Step 5 — Provider multi-pick

/// Lets the user check N providers at once. Default selection
/// pre-populates OpenAI Cheap (the cheapest entry into the
/// translator category). Writes the final set to
/// `UserEnabledProvidersStore` on dismissal.
private struct ProviderMultiPickStep: View {
    @Binding var selectedProviders: Set<RealtimeProviderID>

    private var translators: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter {
            $0.isVisibleInUI && ($0.kind == .realtime || $0.kind == .textPipeline)
        }
    }
    private var mtPlugins: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter { $0.isVisibleInUI && $0.kind == .mtEngine }
    }
    private var voiceEngines: [RealtimeProviderID] {
        RealtimeProviderID.allCases.filter { $0.isVisibleInUI && $0.kind == .voiceEngine }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer().frame(height: 12)

                VStack(spacing: 10) {
                    Text("Pick your providers")
                        .font(.title.weight(.bold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text("Tap each one you want to set up now. You can add more from Settings any time. \(selectedProviders.count) selected.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 22)
                }

                PickGroup(
                    title: "Language Models (pick ≥ 1)",
                    providers: translators,
                    selected: $selectedProviders
                )

                if !mtPlugins.isEmpty {
                    PickGroup(
                        title: "Translation Plugins (optional)",
                        providers: mtPlugins,
                        selected: $selectedProviders
                    )
                }

                PickGroup(
                    title: "Speech Output (optional)",
                    providers: voiceEngines,
                    selected: $selectedProviders
                )

                Spacer().frame(height: 18)
            }
            .padding(.horizontal, 20)
        }
    }
}

private struct PickGroup: View {
    let title: String
    let providers: [RealtimeProviderID]
    @Binding var selected: Set<RealtimeProviderID>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption.weight(.bold))
                .foregroundColor(Constants.Colors.textSecondary)
                .tracking(0.7)
                .padding(.leading, 4)
            VStack(spacing: 8) {
                ForEach(providers, id: \.self) { provider in
                    PickRow(
                        provider: provider,
                        isSelected: selected.contains(provider),
                        toggle: {
                            if selected.contains(provider) {
                                selected.remove(provider)
                            } else {
                                selected.insert(provider)
                            }
                        }
                    )
                }
            }
        }
    }
}

private struct PickRow: View {
    let provider: RealtimeProviderID
    let isSelected: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isSelected ? Constants.Colors.accent : Constants.Colors.textSecondary.opacity(0.5))
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Constants.Colors.textPrimary)
                    Text(provider.shortRoleDescription)
                        .font(.caption2)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Constants.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Constants.Colors.accent.opacity(0.5) : Constants.Colors.cardBorder,
                            lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
