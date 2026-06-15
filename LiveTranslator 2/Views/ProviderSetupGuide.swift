import SwiftUI

/// Reusable "how to get an API key" content for a single provider.
/// Used in two places:
///   1. `OnboardingView` — full-bleed cards on first launch.
///   2. `SettingsView` → AI Providers → expanded provider — embedded
///      as a disclosure so returning users can re-read the steps any
///      time without leaving the Settings screen.
///
/// All copy lives here so the two surfaces stay in sync. To update the
/// guide for a provider, edit `GuideContent.for(provider:)` below — the
/// onboarding and Settings views pick the new text up automatically.
struct ProviderSetupGuide: View {
    let provider: RealtimeProviderID

    var body: some View {
        let content = GuideContent.for(provider: provider)

        VStack(alignment: .leading, spacing: 16) {
            // Header — provider name + one-liner.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: content.icon)
                        .font(.title3.weight(.semibold))
                        .foregroundColor(Constants.Colors.accent)
                    Text(content.displayName)
                        .font(.headline.weight(.semibold))
                        .foregroundColor(Constants.Colors.textPrimary)
                }
                Text(content.tagline)
                    .font(.subheadline)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Strengths — small chips.
            if !content.strengths.isEmpty {
                FlowingTagRow(tags: content.strengths)
            }

            // Pricing one-liner.
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "creditcard")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                Text(content.pricingNote)
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }

            // Step-by-step instructions.
            VStack(alignment: .leading, spacing: 10) {
                Text("How to get your key")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                    .tracking(0.6)

                ForEach(Array(content.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(index + 1)")
                            .font(.caption.weight(.bold))
                            .foregroundColor(Constants.Colors.accent)
                            .frame(width: 18, height: 18)
                            .background(
                                Circle()
                                    .fill(Constants.Colors.accent.opacity(0.12))
                            )
                        Text(step)
                            .font(.footnote)
                            .foregroundColor(Constants.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            // Open signup link.
            if let url = URL(string: content.signupURL) {
                Link(destination: url) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.callout)
                        Text(content.signupCTA)
                            .font(.footnote.weight(.semibold))
                        Spacer()
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    .foregroundColor(Constants.Colors.accent)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Constants.Colors.accent.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Constants.Colors.accent.opacity(0.32), lineWidth: 1)
                    )
                }
            }
        }
    }
}

// MARK: - Content

private struct GuideContent {
    let displayName: String
    let icon: String
    let tagline: String
    let strengths: [String]
    let pricingNote: String
    let steps: [String]
    let signupURL: String
    let signupCTA: String

    static func `for`(provider: RealtimeProviderID) -> GuideContent {
        switch provider {
        case .openAI:
            return GuideContent(
                displayName: "OpenAI Realtime",
                icon: "waveform.path",
                tagline: "Premium speech-to-speech translation with natural voice output. The highest quality option, ideal for important conversations.",
                strengths: ["Best quality", "Native voice", "Full duplex", "Low latency"],
                pricingNote: "Pay-per-use. Roughly $0.06–0.24 per minute depending on voice and audio length. Free credit on signup.",
                steps: [
                    "Open platform.openai.com and create an account (or sign in).",
                    "Add a payment method under Settings → Billing — required even with free credit.",
                    "Go to Settings → API Keys → ‘Create new secret key’.",
                    "Give it a name like ‘SpeechKey’, then click Create.",
                    "Copy the key (starts with ‘sk-…’). You will not be able to see it again.",
                    "Paste it into the field below and tap Save."
                ],
                signupURL: "https://platform.openai.com/api-keys",
                signupCTA: "Open OpenAI API Keys"
            )

        case .openAITranscribe:
            return GuideContent(
                displayName: "OpenAI Cheap (Transcribe + Mini)",
                icon: "tag.fill",
                tagline: "Same OpenAI account as the Realtime provider — different endpoints. Uses gpt-4o-mini-transcribe for speech-to-text and gpt-4o-mini for translation, spoken back via iOS' built-in voices. Roughly 60× cheaper than OpenAI Realtime at the cost of ~1–2 seconds of per-utterance latency.",
                strengths: ["~60× cheaper than Realtime", "Same API key as OpenAI", "Streaming translation", "Wide language support"],
                pricingNote: "About $0.005–$0.008 per minute, vs. ~$0.30/min for OpenAI Realtime. Uses your existing OpenAI key — no separate signup required.",
                steps: [
                    "If you already configured OpenAI Realtime, you're done — the same API key works for both. Just tap Activate.",
                    "If you haven't yet: open platform.openai.com and sign in.",
                    "Add a payment method under Settings → Billing.",
                    "Go to Settings → API Keys → ‘Create new secret key’.",
                    "Copy the key (starts with ‘sk-…’) — it is shown only once.",
                    "Paste it below and tap Save. Both OpenAI providers will pick it up."
                ],
                signupURL: "https://platform.openai.com/api-keys",
                signupCTA: "Open OpenAI API Keys"
            )

        case .groq:
            return GuideContent(
                displayName: "Groq (Whisper + Llama)",
                icon: "bolt.fill",
                tagline: "Fast, low-cost pipeline: Whisper for speech recognition, Llama for translation. Great everyday choice when you don’t need TTS audio output.",
                strengths: ["Generous free tier", "Very fast", "Text-only output", "Wide language support"],
                pricingNote: "Free tier covers everyday use. Beyond the free quota: roughly $0.001 per minute — about 100× cheaper than OpenAI Realtime.",
                steps: [
                    "Open console.groq.com and sign in with Google or GitHub.",
                    "From the left sidebar, choose API Keys.",
                    "Click ‘Create API Key’, give it a name, then Submit.",
                    "Copy the key (starts with ‘gsk_…’). It is only shown once.",
                    "Paste it into the field below and tap Save."
                ],
                signupURL: "https://console.groq.com/keys",
                signupCTA: "Open Groq Console"
            )

        case .qwen:
            return GuideContent(
                displayName: "Qwen3.5-LiveTranslate-Flash",
                icon: "waveform.and.person.filled",
                tagline: "Alibaba's realtime translation model on DashScope. Supports 18 input languages with audio output for 10 of them, ~3-second latency, native voice cloning. Single WebSocket — no separate STT and MT stages. Especially strong on Chinese ↔ English and other East Asian languages.",
                strengths: ["~3s latency", "Native voice output", "18 languages", "Voice cloning", "Strong on East Asian"],
                pricingNote: "About $0.005–$0.008 per minute of audio (DashScope international rates). Free quota for new accounts. Pay-as-you-go after that.",
                steps: [
                    "Open the global DashScope console at bailian.console.alibabacloud.com — sign in with an Alibaba Cloud account.",
                    "From the left sidebar, choose ‘API-KEY’ and create a new key.",
                    "Copy the key (starts with ‘sk-…’). It is only shown once.",
                    "Paste the key below and tap Save. The app uses the international DashScope endpoint (Singapore POP), which works worldwide including mainland China.",
                    "Pick a voice on the row above — Cherry / Nofish work for all 10 audio output languages; the others are Chinese-only."
                ],
                signupURL: "https://bailian.console.alibabacloud.com/",
                signupCTA: "Open DashScope Console"
            )

        case .iflytek:
            return GuideContent(
                displayName: "iFLYTEK (IAT + xftrans)",
                icon: "character.bubble",
                tagline: "Specialist for Chinese and other Asian languages. Uses three credentials (AppID + APIKey + APISecret) bound to a single app project on the GLOBAL console — credentials from the China-only console (xfyun.cn) will not work here.",
                strengths: ["Best for Chinese", "Pay-as-you-go", "Global endpoint", "Strong on Asian languages"],
                pricingNote: "Pay-per-use, very low rates for Chinese audio. Free trial quota on signup. Pricing is in USD on the global console.",
                steps: [
                    "Open global.xfyun.cn (the GLOBAL console — NOT xfyun.cn which is China-only). Create an account.",
                    "From the console sidebar, go to ‘My Applications’ and create a new application.",
                    "Inside the application, enable both ‘Short Form ASR (IAT)’ and ‘Machine Translation (xftrans / ITS)’ services.",
                    "From the application overview, copy three values: AppID, APIKey, and APISecret.",
                    "Paste all three into the matching fields below and tap Save."
                ],
                signupURL: "https://console-global.xfyun.cn/",
                signupCTA: "Open iFLYTEK Global Console"
            )

        case .elevenLabs:
            return GuideContent(
                displayName: "ElevenLabs (Voice Engine)",
                icon: "speaker.wave.3.fill",
                tagline: "Premium AI voices for spoken output. Not a translator — adds high-quality voice to text-only providers (Groq, iFLYTEK, OpenAI Cheap) as an alternative to the built-in iOS voices.",
                strengths: ["Most natural voices", "Voice cloning", "30+ languages", "Customizable settings"],
                pricingNote: "Free tier: ~10,000 characters/month. Paid plans from ~$5/month for more characters. Pay-per-use also available.",
                steps: [
                    "Open elevenlabs.io and create an account (email signup is enough — no credit card for the free tier).",
                    "Click your profile (top-right) → ‘API Keys’. (On the new dashboard: Developers → API Keys.)",
                    "Click ‘Create API Key’. Optionally restrict scope to text_to_speech only — recommended for app keys.",
                    "Copy the key (starts with ‘sk_…’ on new accounts, or a longer random string on older ones).",
                    "Paste it below and tap Save. Pick a voice on the row above — Rachel and Antoni are good defaults for most languages."
                ],
                signupURL: "https://elevenlabs.io/app/settings/api-keys",
                signupCTA: "Open ElevenLabs API Keys"
            )

        case .miniMax:
            return GuideContent(
                displayName: "MiniMax (Voice Engine)",
                icon: "speaker.wave.2.bubble.left.fill",
                tagline: "Chinese-market alternative to ElevenLabs. 300+ system voices across 40+ languages — particularly strong on Mandarin and other Asian languages, accessible from inside the Great Firewall without VPN. Modern accounts only need an API Key; the Group ID is optional and only appears on older dashboards.",
                strengths: ["300+ voices", "40+ languages", "China-friendly", "Strong on Mandarin / Asian"],
                pricingNote: "Generous free trial credits on signup. Pay-per-use after that — speech-02-turbo is ~$0.05 per 1k characters. Counted in characters, not minutes.",
                steps: [
                    "Open platform.minimax.io and create an account (international platform; Chinese mainland users may prefer platform.minimaxi.chat).",
                    "From the left sidebar, choose ‘API Keys’ → ‘Create API Key’. Give it a name, then create.",
                    "Copy the API Key (long Bearer token, shown only once).",
                    "If your dashboard also exposes a Group ID (older accounts only), copy it from the top-right account panel.",
                    "Paste the API Key — and Group ID if you have one — into the fields below and tap Save.",
                    "Pick a voice on the row above — Insightful Speaker is a good multilingual default."
                ],
                signupURL: "https://platform.minimax.io/",
                signupCTA: "Open MiniMax Console"
            )

        default:
            return GuideContent(
                displayName: provider.displayName,
                icon: "questionmark.circle",
                tagline: "Setup guide for this provider is not available yet.",
                strengths: [],
                pricingNote: "See provider documentation for pricing.",
                steps: ["Refer to the provider’s documentation for API-key setup."],
                signupURL: "https://www.google.com/search?q=\(provider.displayName)+API+key",
                signupCTA: "Search the web"
            )
        }
    }
}

// MARK: - Small helpers

/// Compact wrap-around tag row. Uses native `Layout` only for a clean
/// look on narrow screens.
private struct FlowingTagRow: View {
    let tags: [String]

    var body: some View {
        // For just a handful of short tags, an HStack with wrap via
        // `fixedSize` works well enough without bringing in a custom
        // Layout. If the tag count grows past ~6 we should switch to
        // a proper flow layout.
        FlexibleHStack(spacing: 6, lineSpacing: 6) {
            ForEach(tags, id: \.self) { tag in
                Text(tag)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(Constants.Colors.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Constants.Colors.cardBackground)
                    )
                    .overlay(
                        Capsule()
                            .stroke(Constants.Colors.cardBorder, lineWidth: 1)
                    )
            }
        }
    }
}

/// Minimal flow layout: lays children left-to-right and wraps to a new
/// line when running out of horizontal room. Good enough for tag chips
/// on the provider guide.
private struct FlexibleHStack<Content: View>: View {
    let spacing: CGFloat
    let lineSpacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        // Using SwiftUI's Layout protocol introduced in iOS 16. Targets
        // for this app are iOS 17+ per project settings.
        FlowLayout(spacing: spacing, lineSpacing: lineSpacing) {
            content()
        }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rows: [[CGSize]] = [[]]
        var rowWidth: CGFloat = 0
        var height: CGFloat = 0
        var currentRowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let widthIfPlaced = rowWidth + (rows[rows.count - 1].isEmpty ? 0 : spacing) + size.width
            if widthIfPlaced > maxWidth, !rows[rows.count - 1].isEmpty {
                height += currentRowHeight + lineSpacing
                rows.append([])
                rowWidth = 0
                currentRowHeight = 0
            }
            rows[rows.count - 1].append(size)
            rowWidth += (rows[rows.count - 1].count == 1 ? 0 : spacing) + size.width
            currentRowHeight = max(currentRowHeight, size.height)
        }
        height += currentRowHeight

        let width = rows.map { row -> CGFloat in
            row.enumerated().reduce(0) { acc, indexed in
                acc + indexed.element.width + (indexed.offset > 0 ? spacing : 0)
            }
        }.max() ?? 0

        return CGSize(width: min(width, maxWidth), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var currentRowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x - bounds.minX + size.width > maxWidth, x > bounds.minX {
                x = bounds.minX
                y += currentRowHeight + lineSpacing
                currentRowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            currentRowHeight = max(currentRowHeight, size.height)
        }
    }
}
