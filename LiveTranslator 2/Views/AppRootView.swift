import SwiftUI

struct AppRootView: View {
    @StateObject private var viewModel = TranslationViewModel()
    /// Optional only as a historical artifact — the iPad sidebar used to
    /// drive this via `List(selection:)`, which requires Optional<Hashable>.
    /// The iPad rail and the iPhone TabView always write a non-nil value,
    /// so the `?? .translate` fallback below is now purely defensive.
    @State private var selectedTab: AppTab? = .translate
    @State private var hasFinishedSplash = false
    /// Drives the first-launch onboarding presentation. Set on the
    /// `.task` after splash if no provider has credentials AND the
    /// user hasn't explicitly skipped onboarding before. Cleared on
    /// dismiss. Stored as @State (not @AppStorage) because the
    /// dismissal flag is persisted from inside `OnboardingView` —
    /// keeping it as plain state here avoids two-way binding noise.
    @State private var showOnboarding = false
    /// Drives the adaptive root choice. iPad gets `.regular` in BOTH
    /// horizontal and vertical size classes and uses the narrow icon
    /// rail + detail layout. Every iPhone (including Pro Max) reports
    /// `.compact` vertical in landscape, so we keep the familiar
    /// `TabView` along the bottom for them. The vertical-class check
    /// is the critical bit — Pro Max landscape is `horizontal=.regular`
    /// + `vertical=.compact`, which would otherwise trigger the
    /// iPad rail and clip the layout, but with this guard it
    /// correctly stays on the iPhone TabBar.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        ZStack {
            if hasFinishedSplash {
                adaptiveRoot
                    // Color scheme is now user-controllable (Settings →
                    // Appearance). `colorSchemeOverride` returns nil
                    // when the user picked "System" — SwiftUI then
                    // honours the device-wide Display & Brightness
                    // setting. Returns `.light` / `.dark` for the
                    // pinned modes.
                    .preferredColorScheme(viewModel.colorSchemeOverride)
                    .tint(Constants.Colors.accent)
                    .transition(.opacity)
            }

            if !hasFinishedSplash {
                StartupSplashView()
                    .transition(.opacity)
            }
        }
        .task {
            // Check Keychain directly — `viewModel.isAPIKeyConfigured`
            // races with bootstrap's async loadAPIKey call. We poll all
            // three provider slots so that even an iFLYTEK-only or
            // Groq-only user counts as "configured" for the onboarding
            // gate.
            let hasAnyKey: Bool = {
                if KeychainHelper.shared.getAPIKey(for: .openAI) != nil { return true }
                if KeychainHelper.shared.getAPIKey(for: .groq)   != nil { return true }
                if KeychainHelper.shared.getIFlytekCredentialsBundle() != nil { return true }
                return false
            }()
            viewModel.bootstrap()
            // Splash time scales with the user's actual readiness. Returning
            // users (key already configured) get a 1.1s brand glimpse —
            // long enough to feel intentional, short enough that it
            // doesn't get in the way. Conveniently also hides the
            // tail of the realtime websocket handshake kicked off in
            // `bootstrap()`. First-time users see the full BYOK pitch
            // for ~2.2s so they have time to read the value-prop
            // pills before the onboarding sheet appears.
            let splashDuration: UInt64 = hasAnyKey ? 1_100_000_000 : 2_200_000_000
            try? await Task.sleep(nanoseconds: splashDuration)
            withAnimation(.easeOut(duration: 0.3)) {
                hasFinishedSplash = true
            }
            // Phase 8b — let the helper decide whether onboarding
            // should appear. It folds in the alwaysShow debug
            // toggle (Settings → Diagnostics) so the user can
            // iterate on the flow without manually wiping
            // UserDefaults between launches. In production with
            // alwaysShow off, falls back to the original "no keys
            // + not yet dismissed" check.
            let mustShow = OnboardingView.shouldPresentOnLaunch()
            if mustShow && !hasAnyKey {
                showOnboarding = true
            } else if mustShow && UserDefaults.standard.bool(forKey: OnboardingView.alwaysShowKey) {
                // alwaysShow override: skip the no-keys precondition
                // so the user can re-walk the flow even after
                // they've already pasted credentials.
                showOnboarding = true
            }
        }
        .fullScreenCover(isPresented: $showOnboarding) {
            OnboardingView(viewModel: viewModel)
        }
    }

    // MARK: - Adaptive root

    @ViewBuilder
    private var adaptiveRoot: some View {
        // Only true iPads have BOTH dimensions reporting .regular.
        // iPhone Pro Max in landscape is horizontal=.regular,
        // vertical=.compact — that scenario goes to iPhoneRoot, where
        // the TabView at the bottom + the safeAreaInset control
        // button work as intended for compact-height layouts.
        if horizontalSizeClass == .regular && verticalSizeClass == .regular {
            iPadRoot
        } else {
            iPhoneRoot
        }
    }

    /// iPhone (compact width): classic three-tab bottom bar. The view
    /// hierarchy we've been shipping all along — keep it identical so
    /// existing iPhone users see zero change.
    private var iPhoneRoot: some View {
        // TabView's selection wants a non-optional Hashable, but our
        // `selectedTab` is Optional<AppTab> for legacy reasons (see
        // declaration). Adapt with a small custom binding that unwraps
        // on read and assigns directly on write.
        let nonOptionalSelection = Binding<AppTab>(
            get: { selectedTab ?? .translate },
            set: { selectedTab = $0 }
        )
        return TabView(selection: nonOptionalSelection) {
            TranslationView(viewModel: viewModel)
                .tabItem { Label("Translate", systemImage: "waveform") }
                .tag(AppTab.translate)

            SessionHistoryView(viewModel: viewModel)
                .tabItem { Label("Transcripts", systemImage: "text.bubble") }
                .tag(AppTab.transcripts)

            SettingsView(viewModel: viewModel)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
    }

    /// iPad (regular width): narrow icon rail on the left + detail area.
    ///
    /// We previously shipped `NavigationSplitView` here, but the default
    /// sidebar is too wide for a 3-destination app — it stole roughly
    /// 320pt from the translation surface for very little informational
    /// payoff. A 64pt icon-only rail keeps the translate view full-width
    /// while still giving instant top-level navigation.
    ///
    /// Custom `HStack` rather than `NavigationSplitView` because the
    /// split view's "balanced" style can't be squeezed to <240pt without
    /// breaking the collapse behaviour, and the "prominentDetail" style
    /// reintroduces a hide/show toggle we don't want.
    private var iPadRoot: some View {
        HStack(spacing: 0) {
            iPadRail
            iPadDetail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var iPadRail: some View {
        VStack(spacing: 4) {
            Spacer().frame(height: 12)

            RailTabButton(
                icon: "waveform",
                label: "Translate",
                isSelected: (selectedTab ?? .translate) == .translate
            ) {
                selectedTab = .translate
            }

            RailTabButton(
                icon: "text.bubble",
                label: "Transcripts",
                isSelected: (selectedTab ?? .translate) == .transcripts
            ) {
                selectedTab = .transcripts
            }

            RailTabButton(
                icon: "gearshape",
                label: "Settings",
                isSelected: (selectedTab ?? .translate) == .settings
            ) {
                selectedTab = .settings
            }

            Spacer()
        }
        .frame(width: 64)
        .frame(maxHeight: .infinity)
        .background(Constants.Colors.cardBackground)
        .overlay(
            Rectangle()
                .fill(Constants.Colors.cardBorder)
                .frame(width: 1),
            alignment: .trailing
        )
    }

    @ViewBuilder
    private var iPadDetail: some View {
        // Default to `.translate` if nothing is selected (defensive —
        // the rail buttons always assign a non-nil value).
        switch selectedTab ?? .translate {
        case .translate:
            // On iPad the translate view has lots of horizontal room
            // to grow into — center it with a max-width so 13" iPad
            // Pro doesn't stretch transcript lines to unreadable
            // 120-char paragraphs.
            TranslationView(viewModel: viewModel)
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
                .background(Constants.Colors.background)
        case .transcripts:
            SessionHistoryView(viewModel: viewModel)
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
                .background(Constants.Colors.background)
        case .settings:
            SettingsView(viewModel: viewModel)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
                .background(Constants.Colors.background)
        }
    }
}

private enum AppTab: Hashable {
    case translate
    case transcripts
    case settings
}

/// Icon + tiny label, used in the iPad left rail. Selected state gets
/// the accent color and a subtle pill background; everything else fades
/// to the secondary text color so the active destination is unambiguous
/// even at this small size.
private struct RailTabButton: View {
    let icon: String
    let label: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .foregroundColor(
                isSelected
                    ? Constants.Colors.accent
                    : Constants.Colors.textSecondary
            )
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(
                        isSelected
                            ? Constants.Colors.accent.opacity(0.14)
                            : Color.clear
                    )
                    .padding(.horizontal, 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Tiny visible label + larger icon → VoiceOver auto-reads the
        // label, but state context is missing without help. Add an
        // explicit selected/unselected hint so VoiceOver users know
        // which destination is current.
        .accessibilityLabel(label)
        .accessibilityValue(isSelected ? "Selected" : "")
        .accessibilityHint("Switches to the \(label) tab")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct StartupSplashView: View {
    @State private var pulse = false
    @State private var lift = false

    var body: some View {
        ZStack {
            Constants.Colors.background.ignoresSafeArea()

            Circle()
                .fill(Constants.Colors.accent.opacity(0.18))
                .frame(width: 280, height: 280)
                .blur(radius: 44)
                .offset(x: -120, y: -190)
                .scaleEffect(pulse ? 1.08 : 0.94)

            Circle()
                .fill(Color.cyan.opacity(0.12))
                .frame(width: 240, height: 240)
                .blur(radius: 50)
                .offset(x: 128, y: 210)
                .scaleEffect(pulse ? 0.94 : 1.1)

            VStack(spacing: 24) {
                Text("vaitl.ai")
                    .font(.caption.weight(.bold))
                    .foregroundColor(Constants.Colors.accent)
                    .tracking(2.6)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Constants.Colors.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                    )
                    .cornerRadius(8)
                    .opacity(lift ? 1 : 0)

                ZStack {
                    // Soft accent halos behind the icon — keeps the
                    // splash visually alive while the brand mark
                    // itself stays crisp.
                    Circle()
                        .stroke(Constants.Colors.accent.opacity(0.34), lineWidth: 2)
                        .frame(width: 168, height: 168)
                        .scaleEffect(pulse ? 1.14 : 0.92)

                    Circle()
                        .fill(Constants.Colors.accent.opacity(0.18))
                        .frame(width: 148, height: 148)
                        .scaleEffect(pulse ? 1.04 : 0.96)
                        .blur(radius: 16)

                    // SpeechKey brand mark — same PNG as the home
                    // screen AppIcon, served from BrandIcon.imageset
                    // so we can reference it as a regular `Image`
                    // (AppIcon assets are not addressable from code).
                    // Continuous rounded mask gives the iOS app-icon
                    // look, and the subtle shadow lifts it off the
                    // dark background.
                    Image("BrandIcon")
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 132, height: 132)
                        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                        .shadow(color: Constants.Colors.accent.opacity(0.55), radius: 24, x: 0, y: 8)
                }
                .offset(y: lift ? 0 : 12)

                VStack(spacing: 10) {
                    Text("SpeechKey")
                        .font(.system(size: 42, weight: .bold, design: .default))
                        .foregroundColor(Constants.Colors.textPrimary)
                        .multilineTextAlignment(.center)

                    Text("Understand anyone. Anywhere.")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(Constants.Colors.textPrimary.opacity(0.92))

                    Text("Realtime translation for travel, meetings, and the moments where every word matters.")
                        .font(.subheadline)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 14)
                }

                VStack(spacing: 10) {
                    StartupPill(text: "Bring your own API key")
                    StartupPill(text: "Transparent AI costs")
                    StartupPill(text: "No expensive subscriptions")
                }
            }
            .padding(28)
            .offset(y: lift ? 0 : 14)
            .opacity(lift ? 1 : 0.2)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                pulse = true
            }
            withAnimation(.spring(response: 0.75, dampingFraction: 0.82)) {
                lift = true
            }
        }
    }
}

private struct StartupPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundColor(Constants.Colors.textPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Constants.Colors.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Constants.Colors.cardBorder, lineWidth: 1)
            )
            .cornerRadius(8)
    }
}
