import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct TranslationView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ObservedObject var viewModel: TranslationViewModel
    /// Shows the provider-aware setup sheet when the active provider has
    /// no credentials. Replaces the legacy OpenAI-hardcoded sheet.
    @State private var showProviderSetupSheet = false
    /// Bumped whenever the setup sheet writes credentials, so any inline
    /// "has key?" reads elsewhere can re-evaluate. Mirrors the same
    /// counter pattern used by the Settings provider list.
    @State private var setupSheetKeychainVersion: Int = 0
    /// Providers (by rawValue) for which we've ALREADY auto-presented
    /// the setup sheet this app session. Prevents the sheet from
    /// re-popping after the user explicitly tapped Cancel — they can
    /// still re-open it from the "Set Up <Provider>" button on the
    /// error banner. Resets implicitly when the user switches providers
    /// (via `.onChange(of: viewModel.activeProviderID)`).
    @State private var autoShownSetupForProviders: Set<String> = []
    @State private var isReadingTranscriptHistory = false
    @State private var lastAutoScrollAt = Date.distantPast

    /// True on iPad / wide windows. Drives typography scale-up.
    private var isWide: Bool { horizontalSizeClass == .regular }

    /// True in landscape on iPhone (≈430pt vertical), or any compact-
    /// height window. Drives the compact layout variant: tighter
    /// paddings, smaller icons, optional row collapses. Stays
    /// `false` on iPad in any orientation (iPad reports `.regular`
    /// in both dimensions), so iPad keeps its spacious look.
    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    var body: some View {
        ZStack {
            Constants.Colors.background.ignoresSafeArea()

            VStack(spacing: 0) {
                // Minimal chrome — just the header (logo + audio
                // pill). Connection-state + LIVE pill and the
                // duplicate live-status card were removed: they ate
                // ~140pt of vertical real estate that the transcript
                // card now claims instead. Errors still surface via
                // the bottom error banner, and the active provider
                // is named in the header title.
                if !viewModel.isMeetingModeEnabled {
                    headerBar
                } else {
                    meetingModeHeader
                }
                transcriptCards
                    .frame(maxHeight: .infinity, alignment: .top)

                // The big bottom START / STOP bar was retired in
                // favour of the small floating pill (see the
                // bottom-trailing overlay below). It works the same
                // way in portrait, landscape, AND Meeting Mode now,
                // which removes the layout-mode branching that was
                // here previously.
            }

            if viewModel.isDebugOverlayEnabled {
                debugOverlay
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        // Floating Start / Stop pill — bottom-trailing in every
        // layout (portrait, landscape, Meeting Mode). The big
        // full-width control bar that used to live below the
        // transcript card was retired in the UI-cleanup pass; the
        // pill is now the single canonical control. ~140pt wide,
        // 48pt tall — meets Apple's 44pt minimum touch target with
        // room to spare, and leaves the transcript card unobscured.
        //
        // The trailing/bottom paddings here are calibrated so the
        // button has a VISUALLY EVEN ~16pt margin from BOTH the
        // card's right edge AND its bottom edge. The card itself
        // is inset 20pt horizontally and 12pt at the bottom via
        // `transcriptCards`, so:
        //   trailing = 20pt card-inset + 16pt visual gap = 36pt
        //   bottom   = 12pt card-inset + 16pt visual gap = 28pt
        // Landscape uses a tighter visual gap because there's less
        // total height to play with.
        .overlay(alignment: .bottomTrailing) {
            compactSideButton
                .padding(.trailing, isCompactHeight ? 30 : 36)
                .padding(.bottom, isCompactHeight ? 20 : 28)
        }
        .overlay(errorBanner)
        .overlay(alignment: .top) {
            // Demo Mode banner (Section 1.6). Shown when the user
            // entered the app via "Try Demo Mode" — explains the
            // transcript they're seeing isn't from a real session
            // and offers a one-tap exit to the standard flow.
            if viewModel.isDemoModeActive {
                demoModeBanner
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        // Provider-aware setup sheet — replaces the legacy
        // `APIKeySetupView` which was hardcoded to OpenAI and saved
        // any pasted key into the OpenAI Keychain slot regardless of
        // which provider was currently active. The new sheet reads
        // `viewModel.activeProviderID` and routes credentials to the
        // right slot + the right service.
        .sheet(isPresented: $showProviderSetupSheet) {
            ProviderSetupSheet(
                provider: viewModel.activeProviderID,
                viewModel: viewModel,
                keychainVersion: $setupSheetKeychainVersion,
                isPresented: $showProviderSetupSheet
            )
        }
        .onAppear {
            // Auto-present the setup sheet if the active provider is in
            // an auth-failed state AND we haven't already auto-shown it
            // this session (so dismiss-by-Cancel sticks).
            autoPresentSetupSheetIfNeeded()
            // Lazy-connect providers (like iFLYTEK) end their session
            // silently when no audio flows for ~10 s. If the user comes
            // back from Settings/Transcripts and we're sitting in
            // `.idle` / `.disconnected`, eagerly re-open so the UI shows
            // "Connected" and the user doesn't think the app is broken.
            viewModel.ensureProviderConnectedIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            viewModel.handleScenePhaseChange(phase)
        }
        .onChange(of: viewModel.apiConnectionState) { _, _ in
            autoPresentSetupSheetIfNeeded()
        }
        .onChange(of: viewModel.activeProviderID) { _, _ in
            // Provider switched → wipe the "already auto-shown" set so
            // the new provider can re-trigger the sheet if its
            // credentials are missing too.
            autoShownSetupForProviders.removeAll()
            autoPresentSetupSheetIfNeeded()
        }
    }

    /// Present the provider setup sheet IF:
    ///   * The active provider is currently in an auth-failure state
    ///     (either no key configured, or the server rejected the
    ///     stored key with HTTP 401/403).
    ///   * AND we haven't already auto-shown the sheet for this
    ///     provider in this app session — so the user's explicit
    ///     "Cancel" stays sticky.
    ///   * AND the sheet isn't currently visible (would re-trigger
    ///     onChange in a loop).
    ///
    /// The error banner's "Set Up <Provider>" pill ALWAYS reopens the
    /// sheet — that's the deliberate manual escape hatch when the
    /// auto-show has already fired.
    private func autoPresentSetupSheetIfNeeded() {
        guard viewModel.apiConnectionState == .invalidAPIKey else { return }
        guard !showProviderSetupSheet else { return }
        // Don't compete with the first-launch onboarding flow.
        // AppRootView presents OnboardingView as a fullScreenCover until
        // the user explicitly taps "Skip for now" (or completes the
        // last step). TranslationView is already mounted behind that
        // cover, so without this guard `apiConnectionState` ticks over
        // to `.invalidAPIKey` and we stack a provider-specific setup
        // sheet on top of the onboarding — the user sees a second
        // "missing API key" dialog before they ever finish reading the
        // welcome flow. The onboarding ships its own per-provider key
        // entry forms, so suppressing the auto-pop here loses nothing.
        let onboardingDismissed = UserDefaults.standard
            .bool(forKey: OnboardingView.dismissedKey)
        guard onboardingDismissed else { return }
        let providerKey = viewModel.activeProviderID.rawValue
        guard !autoShownSetupForProviders.contains(providerKey) else { return }
        autoShownSetupForProviders.insert(providerKey)
        showProviderSetupSheet = true
    }

    // MARK: - Header / status

    private var headerBar: some View {
        // Landscape on iPhone steals most of the vertical space.
        // Shrink the icon circle, drop the subtitle, and tighten
        // paddings so the transcript card still has room.
        let iconDiameter: CGFloat = isWide ? 46 : (isCompactHeight ? 28 : 34)
        let titleFont: Font = isWide ? .title2.weight(.bold)
                                     : (isCompactHeight ? .subheadline.weight(.bold) : .headline)
        // Bumped from `Constants.Layout.padding` (20) to 24 for the
        // regular case so the leading waveform icon doesn't crowd the
        // safe-area edge. The wide and compact-height variants stay
        // at their existing values since they have their own
        // breathing-room calculus.
        let horizontalPad: CGFloat = isWide ? 28 : (isCompactHeight ? Constants.Layout.padding : 24)
        let verticalPad: CGFloat = isWide ? 22 : (isCompactHeight ? 8 : 16)

        return HStack(spacing: isWide ? 16 : (isCompactHeight ? 10 : 12)) {
            ZStack {
                Circle()
                    .fill(Constants.Colors.accent.opacity(0.16))
                    .frame(width: iconDiameter, height: iconDiameter)

                Image(systemName: "waveform")
                    .font(isWide ? .title : (isCompactHeight ? .callout : .title3))
                    .foregroundColor(Constants.Colors.accent)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(viewModel.mainHeaderTitle)
                    .font(titleFont)
                    .foregroundColor(Constants.Colors.textPrimary)
                    .lineLimit(1)

                // Drop the subtitle row in compact-height to save
                // ~18pt vertical. The header still reads cleanly with
                // just the title.
                if !isCompactHeight {
                    Text(viewModel.mainHeaderSubtitle)
                        .font(isWide ? .subheadline : .caption)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    // Connection-status line. Replaces the old
                    // full-width status bar that we removed in the
                    // UI-cleanup pass — same information (provider +
                    // connection state + latency), now condensed into
                    // a single subtitle row so it doesn't steal
                    // vertical real estate from the transcript card.
                    connectionStatusLine
                }
            }

            Spacer()

            // Audio quick-toggle. Lets the user mute / unmute
            // translation audio mid-conversation without diving into
            // Settings. The pill visually encodes one of three
            // states:
            //   * ON + external output available → accent pill
            //   * OFF                             → muted gray pill
            //   * ON but no external output       → orange warning pill
            //     (audio toggle stays ON but `SpeechOutputService`
            //     suppresses playback until headphones reconnect)
            audioToggleButton

            // NOTE: the three-dot transcript Copy/Share menu used to
            // sit here. It was removed in the UI-cleanup pass — Copy
            // and Share are still available on the Transcripts tab,
            // and the header now stays uncluttered. Don't re-add the
            // ellipsis here without a clear reason.
        }
        .padding(.horizontal, horizontalPad)
        .padding(.vertical, verticalPad)
        .background(.ultraThinMaterial.opacity(0.36))
    }

    /// Tiny dot + text under the language-direction subtitle.
    /// Brings back the provider/connection/latency read-out that
    /// used to live in a full-width status bar — minus the
    /// chrome. Compose:
    ///   ● OpenAI · Connected · 240ms
    /// The dot color encodes connection health (green / yellow /
    /// red / gray) so a glance at the header tells you whether
    /// the translation pipeline is alive.
    private var connectionStatusLine: some View {
        let state = viewModel.activeProviderState
        let latency = viewModel.connectionHealth.latencyMs
        // Use the PIPELINE preset name rather than the underlying
        // provider name. That way the header reads
        // "Hybrid (ZH→EN Optimal) · Connected" instead of
        // "iFLYTEK Live · Connected" when the user has selected
        // Hybrid mode — they see what they configured, not the
        // raw provider ID that backs it.
        let pipelineName = viewModel.currentPipelinePreset.displayName
        // Build the display text. Latency is only rendered when
        // the connection IS up — otherwise the "240ms" suffix is
        // misleading next to "Reconnecting…".
        let parts: [String] = {
            var p = [pipelineName, state.connectionSummary]
            if let latency, state.connectionSummary.lowercased() == "connected" {
                p.append("\(latency)ms")
            }
            return p
        }()
        return HStack(spacing: 6) {
            Circle()
                .fill(state.statusColor)
                .frame(width: 6, height: 6)
            Text(parts.joined(separator: " · "))
                .font(.caption2.weight(.medium))
                .foregroundColor(Constants.Colors.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Provider \(state.displayName), \(state.connectionSummary)")
    }

    /// Compact pill button next to the title that flips
    /// `viewModel.isAudioEnabled`. The control is intentionally
    /// always tap-able even when no external audio route is active
    /// — toggling lets the user pre-arm "audio on" before they put
    /// in their AirPods. The orange warning state tells them why
    /// they hear nothing yet.
    private var audioToggleButton: some View {
        let isOn = viewModel.isAudioEnabled
        let hasExternalRoute = viewModel.isExternalAudioOutputActive

        // Decide visual tint. The three-state mapping lives here so
        // the rest of the view doesn't have to know about route
        // semantics — it just renders whatever color/icon we hand it.
        let tint: Color = {
            if !isOn { return Constants.Colors.textSecondary }
            if !hasExternalRoute { return .orange }
            return Constants.Colors.accent
        }()
        let iconName: String = isOn
            ? (hasExternalRoute ? "speaker.wave.2.fill" : "speaker.wave.2.bubble.left.fill")
            : "speaker.slash.fill"
        let label: String = {
            if !isOn { return "Audio Off" }
            if !hasExternalRoute { return "No Output" }
            return "Audio On"
        }()
        let accessibilityHint: String = {
            if !isOn { return "Tap to enable translation audio. Requires headphones or external speaker." }
            if !hasExternalRoute { return "Audio enabled but no external output connected. Tap to disable." }
            return "Tap to mute translation audio."
        }()

        return Button {
            viewModel.isAudioEnabled.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: iconName)
                    .font(.caption.weight(.semibold))
                Text(label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundColor(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(0.15))
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(accessibilityHint)
    }

    // NOTE: `transcriptMenu` (Section 11 ellipsis menu) was removed
    // in the UI-cleanup pass. The Copy / Share TXT / Share Markdown
    // actions are still reachable from the Transcripts tab — there
    // was no reason to also have them in the live translation
    // header, where they ate space and confused users who thought
    // the three-dot icon was non-functional.

    // NOTE: the following private views were removed in the
    // UI-cleanup pass:
    //   * `statusBar`            — full-width row at the top
    //   * `connectionStatusPill` — "OpenAI · Connected" tag
    //   * `liveStatusPill`       — "LIVE" tag during recording
    //   * `share(text:filename:)`— helper for the (removed)
    //                              transcript ellipsis menu
    // Recording state is communicated by the floating Start/Stop
    // pill color (red = live). Connection state is reported via
    // the bottom error banner when something actually fails — the
    // happy-path "Connected" tag was decorative noise.

    // MARK: - Transcript

    private var transcriptCards: some View {
        // The translation card now extends ALL the way to the bottom
        // safe-area, with the floating Start/Stop pill rendered as
        // an overlay sitting OVER the card's lower-right corner.
        // To stop transcript text from being covered by the pill,
        // the ScrollView's inner content has aggressive bottom
        // padding (~94pt) so the last line of text always clears
        // the pill's footprint — even if the user scrolls to the
        // very end. The space under the pill becomes a deliberate
        // "dead zone" within the card.
        //
        // Phase 3 — when the iFLYTEK Hybrid pipeline is active we
        // swap the single-column `translationFocusCard` out for a
        // three-column `MeetingTranscriptView`. Same outer paddings
        // so the floating Start/Stop pill still aligns correctly.
        VStack(spacing: 0) {
            if shouldShowMeetingView {
                MeetingTranscriptView(store: viewModel.meetingStore)
                    // Bottom padding mirrors the legacy card's
                    // inner scroll padding — keeps the last line
                    // from sliding under the floating pill.
                    .padding(.bottom, 94)
            } else {
                translationFocusCard
            }
        }
        .padding(.horizontal, Constants.Layout.padding)
        .padding(.top, isCompactHeight ? 6 : 12)
        // Just enough bottom padding to keep the card off the very
        // edge of the safe-area for visual breathing room. The
        // floating pill ALSO has its own bottom inset (26pt in
        // portrait), so the pill sits comfortably above the home
        // indicator.
        .padding(.bottom, isCompactHeight ? 8 : 12)
    }

    /// Decide whether to render the 3-column Meeting view. Today
    /// that's the iFLYTEK Hybrid pipeline (IST + OpenAI MT), since
    /// that's the only path populating the meeting store. Adding
    /// future Meeting-Mode pipelines is just an OR on this guard.
    ///
    /// We DON'T gate on `viewModel.isMeetingModeEnabled` because
    /// that flag is a separate iFLYTEK-IAT-era pre-Phase-2 feature
    /// that pre-dated the 3-column store. The Hybrid pipeline IS
    /// the meeting mode now.
    private var shouldShowMeetingView: Bool {
        viewModel.activeProviderID == .iflytek
            && HybridModeSettings.useOpenAIMT
    }

    private var translationFocusCard: some View {
        // Landscape shrinks the card header (icon + "ENGLISH / Live
        // Translation") to a compact corner label so transcript
        // text gets the headroom. Portrait + iPad keep the full
        // header for emphasis.
        let headerIconFont: Font = isCompactHeight ? .caption.weight(.semibold) : .title3
        let headerLanguageFont: Font = isCompactHeight ? .caption2.weight(.bold) : .caption.bold()
        let headerTitleFont: Font = isCompactHeight ? .caption.weight(.semibold) : .title3.weight(.semibold)
        let headerSpacing: CGFloat = isCompactHeight ? 6 : 10
        let cardVStackSpacing: CGFloat = isCompactHeight ? 8 : 18
        return VStack(alignment: .leading, spacing: cardVStackSpacing) {
            HStack(spacing: headerSpacing) {
                Image(systemName: "text.bubble.fill")
                    .font(headerIconFont)
                    .foregroundColor(Constants.Colors.accent)

                VStack(alignment: .leading, spacing: 1) {
                    Text(viewModel.selectedOutputLanguage.name.uppercased())
                        .font(headerLanguageFont)
                        .foregroundColor(Constants.Colors.textSecondary)
                        .tracking(1.0)

                    Text("Live Translation")
                        .font(headerTitleFont)
                        .foregroundColor(Constants.Colors.textPrimary)
                }

                Spacer()

                if viewModel.recordingState == .recording && viewModel.outputTranscript.isEmpty {
                    ProgressView()
                        .tint(Constants.Colors.accent)
                }

                // Clear-current-state button. Only shown when there is
                // something to clear AND we're not actively recording —
                // a stray tap during a live session would wipe the
                // running translation, which is irreversible and
                // genuinely scary mid-conversation. Hidden during
                // recording per UX request.
                if viewModel.recordingState != .recording &&
                   (!viewModel.outputTranscript.isEmpty || !viewModel.liveTranscript.isEmpty) {
                    Button {
                        viewModel.clearTranscripts()
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: "eraser.fill")
                            .font(.callout)
                            .foregroundColor(Constants.Colors.textSecondary)
                            .padding(8)
                            .background(Constants.Colors.cardBackground)
                            .clipShape(Circle())
                            .overlay(
                                Circle().stroke(Constants.Colors.cardBorder, lineWidth: 1)
                            )
                    }
                    .accessibilityLabel("Clear current translation")
                }
            }

            TranscriptScrollView(
                transcript: viewModel.outputTranscript,
                isReadingHistory: $isReadingTranscriptHistory,
                lastAutoScrollAt: $lastAutoScrollAt,
                placeholder: translationPlaceholder,
                fontSize: viewModel.liveTranslationFontSize.pointSize
            )
        }
        // iPad gets noticeably more inner padding so the text doesn't sit
        // glued to the card edge. Landscape shrinks to 12pt — vertical
        // headroom is scarce, every wasted pixel costs a line of text.
        .padding(isWide ? 32 : (isCompactHeight ? 14 : 22))
        // Claim the full vertical band the parent gives us. Without
        // `maxHeight: .infinity` the card collapses to the size of
        // its content (just the title row when the transcript is
        // empty, ~340pt with the previous ScrollView cap), leaving
        // a big empty band below — exactly the "field isn't bigger"
        // complaint the user reported after the UI cleanup pass.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: Constants.Layout.cardCornerRadius)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(Constants.Layout.cardCornerRadius)
    }

    private var translationPlaceholder: String {
        switch viewModel.recordingState {
        case .recording:
            return "Listening..."
        case .processing:
            return "Finishing translation..."
        case .idle, .error:
            return "Start the translator to see the \(viewModel.selectedOutputLanguage.name) translation."
        }
    }

    // MARK: - Meeting Mode + Demo Mode header

    /// Demo Mode top banner. Stays visible while
    /// `isDemoModeActive`. The user can exit at any time — flipping
    /// the flag back off restores the normal main view (and the
    /// next session uses real provider data).
    private var demoModeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "play.rectangle.fill")
                .foregroundColor(Constants.Colors.accent)
                .font(.callout.weight(.semibold))

            VStack(alignment: .leading, spacing: 1) {
                Text("Demo Mode")
                    .font(.caption.weight(.bold))
                    .foregroundColor(Constants.Colors.textPrimary)
                Text("You're viewing a sample conversation. Connect an API key to translate live.")
                    .font(.caption2)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }

            Spacer()

            Button {
                viewModel.isDemoModeActive = false
            } label: {
                Text("Exit")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Constants.Colors.accent))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Constants.Colors.accent.opacity(0.4), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.25), radius: 8, x: 0, y: 4)
    }

    /// Slim header shown while Meeting Mode is on. Just a single
    /// row with the audio toggle + an "Exit Meeting Mode" button —
    /// no waveform icon, no provider title, so every pixel below
    /// belongs to the transcript card.
    private var meetingModeHeader: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.isMeetingModeEnabled = false
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                    Text("Exit Meeting Mode")
                        .font(.caption.weight(.semibold))
                }
                .foregroundColor(Constants.Colors.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Constants.Colors.cardBackground))
                .overlay(Capsule().stroke(Constants.Colors.cardBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)

            Spacer()

            audioToggleButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial.opacity(0.36))
    }

    // MARK: - Control button + overlays
    //
    // The full-width `controlButton` (HoldToTalkButton with the big
    // "START TRANSLATOR" label) was retired in the UI-cleanup pass.
    // The compact floating pill below is now the single canonical
    // control in every layout. `HoldToTalkButton` is still in the
    // codebase for callers we don't own (e.g. Watch) but is no
    // longer referenced from this view.

    /// Compact landscape variant of the START/STOP control. Section 2
    /// of the Stabilization spec called out three bugs here:
    /// "Start/Stop disappears", "layout clipping", "controls
    /// inaccessible". The fixes:
    ///   * Min frame `minHeight: 44` enforces Apple's HIG touch
    ///     target even when the system font shrinks.
    ///   * Heavier shadow + solid background so the pill is
    ///     readable against the underlying transcript card no
    ///     matter what content's behind it.
    ///   * Explicit `accessibilitySortPriority` so VoiceOver lands
    ///     on the record button first, not on the transcript text.
    ///   * Larger horizontal padding leaves the pill clear of the
    ///     iPhone's bottom-trailing rounded-corner safe-area, which
    ///     was the actual cause of "controls inaccessible" reports
    ///     on the iPhone 14/15 Pro Max in landscape — the
    ///     home-indicator radius ate the bottom-right corner.
    private var compactSideButton: some View {
        Button {
            viewModel.toggleRecording()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: compactSideIcon)
                    .font(.callout.weight(.semibold))
                Text(compactSideLabel)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(minHeight: 44)
            .foregroundColor(compactSideForeground)
            // Match the transcript card's corner radius so the pill
            // visually belongs to the same family as the card it
            // floats over. Capsule (fully-rounded) used to look like
            // a foreign element on top of the 16pt rounded card.
            .background(
                RoundedRectangle(cornerRadius: Constants.Layout.cardCornerRadius, style: .continuous)
                    .fill(compactSideBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Constants.Layout.cardCornerRadius, style: .continuous)
                    .stroke(compactSideStroke, lineWidth: 1.5)
            )
            .shadow(color: .black.opacity(0.45), radius: 14, x: 0, y: 6)
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.canUseTranslator || viewModel.recordingState == .processing)
        .opacity(viewModel.canUseTranslator ? 1 : 0.62)
        .accessibilityLabel(compactSideAccessibilityLabel)
        .accessibilitySortPriority(1)
    }

    private var compactSideLabel: String {
        switch viewModel.recordingState {
        case .idle:        return viewModel.canUseTranslator ? "Start" : "Setup"
        case .recording:   return "Stop"
        case .processing:  return "…"
        case .error:       return "Retry"
        }
    }

    private var compactSideIcon: String {
        switch viewModel.recordingState {
        case .recording:  return "stop.fill"
        case .processing: return "waveform"
        case .error:      return "exclamationmark.triangle.fill"
        case .idle:       return viewModel.canUseTranslator ? "mic.fill" : "wifi"
        }
    }

    private var compactSideForeground: Color {
        switch viewModel.recordingState {
        case .recording: return .white
        case .idle, .processing, .error: return .white
        }
    }

    private var compactSideBackground: Color {
        switch viewModel.recordingState {
        case .idle:       return viewModel.canUseTranslator ? Constants.Colors.accent : Color.gray.opacity(0.5)
        case .recording:  return Constants.Colors.liveRed
        case .processing: return Color.gray.opacity(0.6)
        case .error:      return Color.red.opacity(0.85)
        }
    }

    private var compactSideStroke: Color {
        switch viewModel.recordingState {
        case .idle:       return Constants.Colors.accent.opacity(0.6)
        case .recording:  return Constants.Colors.liveRed.opacity(0.9)
        case .processing: return Color.gray
        case .error:      return Color.red
        }
    }

    private var compactSideAccessibilityLabel: String {
        switch viewModel.recordingState {
        case .idle:       return viewModel.canUseTranslator ? "Start translator" : viewModel.translatorButtonUnavailableText
        case .recording:  return "Stop translator"
        case .processing: return "Translating…"
        case .error(let message): return message
        }
    }

    private var errorBanner: some View {
        Group {
            if let error = viewModel.errorMessage {
                // Section 4: route raw error strings through
                // `ErrorTranslator` so the banner always shows
                // what/why/what-to-do instead of HTTP codes. If
                // translation produces `.unknown` (the catch-all),
                // we still get a friendly placeholder so the user
                // never sees `RealtimeError(domain: …)` text.
                let friendly = ErrorTranslator.translate(
                    error,
                    providerLabel: viewModel.activeProviderID.displayName
                )
                VStack {
                    Spacer()
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.yellow)
                            .padding(.top, 2)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(friendly.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                            Text(friendly.cause)
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.95))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("→ \(friendly.action)")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.white)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 2)

                            // Context-aware action. When the failure is
                            // an auth issue, surface a clear "Set Up X"
                            // CTA — that's the only thing the user can
                            // actually do to recover. For everything
                            // else, keep the small reload icon.
                            errorBannerActionRow
                        }

                        Spacer(minLength: 0)
                    }
                    .padding()
                    .background(Color.red.opacity(0.9))
                    .cornerRadius(12)
                    .padding(.horizontal, Constants.Layout.padding)
                    .padding(.bottom, 116)
                }
                .transition(.move(edge: .bottom))
            }
        }
    }

    @ViewBuilder
    private var errorBannerActionRow: some View {
        if viewModel.apiConnectionState == .invalidAPIKey {
            Button {
                showProviderSetupSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "key.fill")
                        .font(.caption.weight(.semibold))
                    Text("Set Up \(viewModel.activeProviderID.displayName)")
                        .font(.caption.weight(.semibold))
                }
                .foregroundColor(.red)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.white)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Set up API key for \(viewModel.activeProviderID.displayName)")
        } else {
            Button {
                viewModel.retryConnection()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                    Text("Retry")
                        .font(.caption.weight(.semibold))
                }
                .foregroundColor(.red)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.white)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Retry connection")
        }
    }

    private var debugOverlay: some View {
        VStack {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("DEBUG")
                        .font(.caption2.bold())
                        .foregroundColor(Constants.Colors.textSecondary)

                    Text("\(viewModel.connectionStatusText) · \(viewModel.connectionHealth.quality.rawValue)")
                        .font(.caption.bold())
                        .foregroundColor(Constants.Colors.textPrimary)

                    Text("Latency \(viewModel.connectionHealth.latencyMs.map { "\($0)ms" } ?? "n/a") · Queue \(viewModel.connectionHealth.queuedAudioChunks) · Drops \(viewModel.connectionHealth.droppedAudioChunks)")
                        .font(.caption2)
                        .foregroundColor(Constants.Colors.textSecondary)
                }

                Spacer()
            }
            .padding(12)
            .background(.ultraThinMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Constants.Colors.cardBorder, lineWidth: 1)
            )
            .cornerRadius(12)
            .padding(.horizontal, Constants.Layout.padding)
            .padding(.top, 92)

            Spacer()
        }
    }
}

// MARK: - RecordingWaveform
//
// The `RecordingWaveform` wrapper was removed in the UI-cleanup
// pass — it was only referenced by the (also removed) `statusBar`.
// `WaveformView` itself is still in the codebase; if a future view
// needs an inline amplitude strip, instantiate it directly.

// MARK: - TranscriptScrollView

/// Renders the live transcript as a `LazyVStack` of segments. Each finalized
/// sentence is its own `Text` view, so streaming a new delta only invalidates
/// the *streaming* row at the bottom — the bulk of the transcript above never
/// re-lays out. This single change eliminates the dominant freeze cause on
/// long recordings.
///
/// Auto-scroll
/// -----------
/// We use iOS 17's `defaultScrollAnchor(.bottom)` which keeps the scroll view
/// pinned to the bottom as content grows — without any explicit `scrollTo`
/// calls and crucially without `withAnimation`. The previous implementation
/// throttled scrolls to 5.5 Hz and animated each scroll for 180 ms, which
/// made new transcript deltas appear *visually* delayed even though they had
/// already been added to the data model. New text now becomes visible on the
/// very next frame.
private struct TranscriptScrollView: View {
    let transcript: LiveTranscript
    @Binding var isReadingHistory: Bool
    @Binding var lastAutoScrollAt: Date  // retained for API compat, no longer used
    let placeholder: String
    /// Point size for the committed segments and the streaming buffer.
    /// Driven by `viewModel.liveTranslationFontSize.pointSize`. Default
    /// 26 matches the historical hardcoded value so callers that don't
    /// supply a size get the same look as before.
    var fontSize: CGFloat = 26

    /// Pulled from the SwiftUI environment so the inner ScrollView's
    /// min/max height can adapt to compact-height windows (iPhone
    /// landscape). Without this, the ScrollView's fixed 220 minHeight
    /// pushes the control button off-screen in landscape.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    /// Regular horizontal size class ≈ iPad (or iPhone Pro Max in
    /// landscape). On these wide canvases the 26pt default font reads
    /// tiny from a meeting-table distance, and the historical 340pt
    /// max-height cap left the bottom half of the screen empty. We
    /// upscale the font and lift the height cap when this is true.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var isWide: Bool { horizontalSizeClass == .regular }

    /// Effective render size for transcript text.
    ///
    /// Three-way scaling:
    ///   * iPad (`isWide`)             → ×1.6 — readable across a
    ///     conference table.
    ///   * iPhone landscape
    ///     (`isCompactHeight`)         → ×0.72 — vertical real estate
    ///     is the constraint; 26pt portrait → ~18.7pt landscape
    ///     keeps several lines visible at once instead of two oversized
    ///     ones spilling off the bottom.
    ///   * iPhone portrait (default)   → ×1.0 (user's chosen size).
    private var effectiveFontSize: CGFloat {
        if isWide { return fontSize * 1.6 }
        if isCompactHeight { return fontSize * 0.72 }
        return fontSize
    }

    /// Placeholder ("Start the translator to see the X translation.")
    /// font size.
    ///   * iPad         → 38pt — fills the empty card.
    ///   * Landscape    → 14pt — the sentence is long-ish, anything
    ///     bigger spills onto a fourth line and the user reads
    ///     "Start the translator to see..." cut off.
    ///   * Portrait     → 24pt — original design.
    private var effectivePlaceholderFontSize: CGFloat {
        if isWide { return 38 }
        if isCompactHeight { return 14 }
        return 24
    }

    private let streamingID = "live-streaming-row"

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    // Phase 9F — bumped from 10 to 16. Each
                    // segment in the meeting transcript
                    // corresponds to a pause-bounded utterance
                    // (IST's `sub_end` marker). Larger inter-
                    // segment spacing makes those pauses feel
                    // like visual breaks between speech bubbles,
                    // not one continuous block of text.
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if transcript.isEmpty {
                            Text(placeholder)
                                .font(.system(size: effectivePlaceholderFontSize, weight: .semibold, design: .default))
                                .foregroundColor(Constants.Colors.textSecondary)
                                .lineSpacing(6)
                                .minimumScaleFactor(0.7)
                                .lineLimit(4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.bottom, 24)
                        } else {
                            // Phase 8 — render-side sentence split.
                            // Each finalised segment is broken into
                            // one bubble per sentence so long
                            // translations don't read as a wall of
                            // text. The data layer (LiveTranscript /
                            // TranscriptSegment) stays untouched —
                            // copy/export and persistence still see
                            // the original segment shape.
                            // Phase 9F — render each sentence
                            // inside its own rounded chat-bubble
                            // background. Within a segment (one
                            // pause-bounded utterance) sentences
                            // sit close together; segments
                            // themselves are separated by the
                            // larger outer `LazyVStack` spacing.
                            // The result reads like distinct
                            // speech blobs rather than a single
                            // running paragraph.
                            ForEach(transcript.segments) { segment in
                                let sentences = SentenceSplitter.split(segment.text)
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(Array(sentences.enumerated()), id: \.offset) { _, sentence in
                                        Text(sentence)
                                            .font(.system(size: effectiveFontSize, weight: .semibold, design: .default))
                                            .foregroundColor(Constants.Colors.textPrimary)
                                            .lineSpacing(6)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 10)
                                            .background(
                                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                    .fill(Color(.secondarySystemBackground))
                                            )
                                    }
                                }
                            }

                            // Render-side dedup guard. Show streaming
                            // text only when it's not visually a duplicate
                            // of the last sealed segment.
                            //
                            // ARCHITECTURE NOTE: the Text view here has NO
                            // `.id(...)` modifier. The scroll-to-latest
                            // anchor lives on the SEPARATE `Color.clear`
                            // view below.
                            //
                            // Why: a previous version put `.id(streamingID)`
                            // on BOTH branches of the if/else (Text and
                            // Color.clear), with the same constant id. That
                            // caused SwiftUI to reuse the view identity
                            // across content changes — when streaming went
                            // empty, the Text view stayed on screen with
                            // its last-seen content, producing the "ghost
                            // duplicate" the user reported. Proven with
                            // a DBG screenshot showing segs=2 / stream=0 /
                            // vis=0 yet a stale [STR] block still
                            // rendered. Decoupling the anchor from the
                            // conditional view lets SwiftUI properly
                            // destroy the Text when its content drops
                            // away, while the anchor stays put.
                            let visibleStreaming = transcript.streamingVisibleText
                            if !visibleStreaming.isEmpty {
                                // Phase 9F — streaming-partial
                                // bubble: same shape as the
                                // finalised segments but with a
                                // slightly fainter background +
                                // border so the user can see it's
                                // a live cursor, not a locked
                                // translation.
                                Text(visibleStreaming)
                                    .font(.system(size: effectiveFontSize, weight: .semibold, design: .default))
                                    .foregroundColor(Constants.Colors.textPrimary)
                                    .lineSpacing(6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(Color(.secondarySystemBackground).opacity(0.6))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
                                    )
                            }

                            // Scroll-to-latest anchor — always present so
                            // the `proxy.scrollTo(streamingID, …)` target
                            // is stable regardless of whether the streaming
                            // Text above is currently rendered.
                            Color.clear
                                .frame(height: 1)
                                .id(streamingID)
                        }
                    }
                    // Reserved "dead zone" below the last line of
                    // transcript content. The floating Start/Stop pill
                    // (anchored bottom-trailing on the TranslationView)
                    // sits OVER this region — text rendered here
                    // would be visually covered by the pill, so we
                    // simply forbid it from going that low. ~94pt
                    // covers a 48pt pill + 26pt bottom inset + ~20pt
                    // visual breathing room.
                    .padding(.bottom, 94)
                }
                .defaultScrollAnchor(.bottom)
                // UI-cleanup-v2: the ScrollView claims ALL available
                // vertical space in every layout — portrait, landscape,
                // iPad. The previous portrait cap of 340pt was the
                // visible "field didn't get bigger" symptom after the
                // chrome was removed; with that cap gone the card
                // grows from header to bottom-trailing pill, which is
                // exactly where the empty real estate was.
                //
                // minHeight is kept modest (~140pt) so the empty
                // placeholder still has presence before any text
                // arrives, even in landscape.
                .frame(
                    minHeight: isCompactHeight ? 80 : (isWide ? 420 : 200),
                    maxHeight: .infinity
                )
                .scrollIndicators(.visible)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { _ in
                            isReadingHistory = true
                        }
                )

                if isReadingHistory && !transcript.isEmpty {
                    Button {
                        isReadingHistory = false
                        // No withAnimation here — snap immediately to the
                        // latest content. With `defaultScrollAnchor(.bottom)`
                        // future content will keep itself pinned.
                        proxy.scrollTo(streamingID, anchor: .bottom)
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title2)
                            .foregroundColor(Constants.Colors.accent)
                            .padding(8)
                            .background(.ultraThinMaterial)
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("Jump to latest translation")
                    // Positioned in the bottom-trailing dead-zone of
                    // the card, LEFT of (and visually paired with)
                    // the floating Start/Stop pill that lives on the
                    // parent TranslationView. The pill spans the
                    // rightmost ~176pt of the bottom band; the
                    // scroll-to-latest dot sits about 16pt to the
                    // pill's left, vertically centred with it. Result:
                    //   [● scroll]  [  ▶ Start  ]
                    // No overlap with transcript text (text is forbidden
                    // from the bottom 94pt of the scroll content) and a
                    // visible breathing gap before the pill.
                    .padding(.bottom, isCompactHeight ? 14 : 22)
                    .padding(.trailing, isCompactHeight ? 140 : 160)
                }
            }
        }
    }
}
