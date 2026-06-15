import SwiftUI

// MARK: - MeetingTranscriptView (Phase 3)
//
// Three-column transcript view for the China-meeting use case:
//   ZH source  ·  EN translation  ·  DE translation
//
// Reads from `MeetingTranscriptStore`, which the iFLYTEK Hybrid
// pipeline populates in parallel to the legacy single-column
// transcript. The view is purely a renderer — it never mutates
// the store and never talks to a provider service directly.
//
// Layout strategy
//   * Wide horizontal size class (iPad, landscape iPhone) →
//     three columns side by side, each independently scrollable.
//   * Compact horizontal size class (portrait iPhone) → segmented
//     picker selects which language column is visible.
//
// Each column scrolls independently per the Phase 2 decision —
// synchronizing scroll across columns would mean either jumping
// jankily on translation-delay or hiding the user's current
// reading position. Independent scrolling lets a moderator follow
// the ZH column while listeners follow EN or DE at their own
// pace.
//
// Fallback banner
//   When `translateToGermanEnabled` is OFF or the most recent DE
//   call failed, the DE column shows a small banner so the user
//   understands why no German rows are appearing. This is the
//   "visible fallback" decision from the Phase 2 spec.

struct MeetingTranscriptView: View {

    @ObservedObject var store: MeetingTranscriptStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// Compact horizontal size class selects a single column via
    /// segmented picker. Default to EN since most readers in a
    /// Bosch/UAES China meeting are non-native Chinese speakers.
    @State private var selectedColumn: Column = .en

    /// Mirror of `HybridModeSettings.translateToGermanEnabled` for
    /// the live banner. Re-read on `onAppear` so a Settings change
    /// reflects without restart. The banner is informational, not
    /// reactive — a switch flip mid-session still works because
    /// the toggle gates the chained MT in `IFlytekRealtimeService`,
    /// not here.
    @State private var deTranslationEnabled: Bool = HybridModeSettings.translateToGermanEnabled

    enum Column: String, CaseIterable, Identifiable {
        case zh, en, de
        var id: String { rawValue }

        var title: String {
            switch self {
            case .zh: return "中文"
            case .en: return "English"
            case .de: return "Deutsch"
            }
        }

        var flag: String {
            switch self {
            case .zh: return "🇨🇳"
            case .en: return "🇬🇧"
            case .de: return "🇩🇪"
            }
        }

        var accent: Color {
            switch self {
            case .zh: return .red       // PRC red
            case .en: return .blue      // Union flag blue
            case .de: return .yellow    // BRD gold accent
            }
        }
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                wideLayout
            } else {
                compactLayout
            }
        }
        .onAppear {
            deTranslationEnabled = HybridModeSettings.translateToGermanEnabled
        }
    }

    // MARK: - Wide layout (3 columns side-by-side)

    private var wideLayout: some View {
        HStack(spacing: 12) {
            column(.zh)
            column(.en)
            column(.de)
        }
        .padding(.horizontal, 12)
    }

    // MARK: - Compact layout (segmented picker + single column)

    private var compactLayout: some View {
        VStack(spacing: 8) {
            // Segmented picker — uses the column accent in the
            // selection. Tap a flag to switch which language is
            // visible. The picker stays pinned at the top while
            // the column below scrolls.
            Picker("", selection: $selectedColumn) {
                ForEach(Column.allCases) { col in
                    Text("\(col.flag) \(col.title)").tag(col)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)

            column(selectedColumn)
                .padding(.horizontal, 12)
        }
    }

    // MARK: - Column builder

    @ViewBuilder
    private func column(_ col: Column) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Per-column header — flag + label + segment count.
            // The count helps a moderator gauge whether the
            // column has fallen behind (e.g. DE shows 2 while ZH
            // shows 5 → MT is lagging).
            HStack {
                Text(col.flag)
                    .font(.title3)
                Text(col.title.uppercased())
                    .font(.caption.weight(.bold))
                    .foregroundStyle(col.accent)
                Spacer()
                Text("\(segmentCount(for: col))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)

            // Fallback banner — only on DE column when disabled.
            if col == .de, !deTranslationEnabled {
                deDisabledBanner
            }

            // Scrollable segment list. AutoScroll to the latest
            // segment by ID so the column tracks the live cursor;
            // the user can still scroll back manually, the
            // `scrollTo` only fires when a new ID appears.
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    // Phase 9F — bumped outer spacing from 6
                    // to 14. Each segment is a pause-bounded
                    // utterance (IST `sub_end`), so a larger
                    // gap between segments visualises the
                    // speaker pause as a break between chat
                    // bubbles.
                    LazyVStack(alignment: .leading, spacing: 14) {
                        // Phase 8 — each segment is broken into
                        // one bubble per sentence for readability.
                        // Phase 9F bumped inner sentence spacing
                        // and the bubble padding so sentence
                        // boundaries are visually obvious even
                        // inside one segment.
                        // The IDs stay segment-scoped (so the
                        // scroll-to-latest anchor still tracks
                        // the right row) but sentences inside
                        // share a sub-id via enumerated offset.
                        ForEach(segments(for: col)) { segment in
                            let sentences = SentenceSplitter.split(segment.text)
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(sentences.enumerated()), id: \.offset) { _, sentence in
                                    Text(sentence)
                                        .font(.body)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .background(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .fill(Color(.secondarySystemBackground))
                                        )
                                }
                            }
                            .id(segment.id)
                        }

                        // Streaming partial (EN / DE only — ZH
                        // never streams, it's always a final).
                        if let partial = streamingPartial(for: col), !partial.isEmpty {
                            Text(partial)
                                .font(.body.italic())
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(col.accent.opacity(0.4), lineWidth: 1)
                                )
                                .id("\(col.rawValue)-streaming")
                        }
                    }
                    .padding(.horizontal, 4)
                }
                // Track the latest segment count + streaming
                // hash so we auto-scroll on every new arrival.
                .onChange(of: segments(for: col).count) { _, _ in
                    scrollToBottom(proxy: proxy, col: col)
                }
                .onChange(of: streamingPartial(for: col)) { _, _ in
                    scrollToBottom(proxy: proxy, col: col)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(.systemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(col.accent.opacity(0.15), lineWidth: 1)
        )
    }

    // MARK: - DE-disabled banner

    private var deDisabledBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Deutsch deaktiviert")
                    .font(.caption.weight(.semibold))
                Text("In Einstellungen → Audio aktivieren")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.1))
        )
    }

    // MARK: - Store accessors

    private func segments(for col: Column) -> [TranscriptSegment] {
        switch col {
        case .zh: return store.zhSegments
        case .en: return store.enSegments
        case .de: return store.deSegments
        }
    }

    private func segmentCount(for col: Column) -> Int {
        segments(for: col).count
    }

    private func streamingPartial(for col: Column) -> String? {
        switch col {
        case .zh: return store.zhStreaming.isEmpty ? nil : store.zhStreaming
        case .en: return store.enStreaming.isEmpty ? nil : store.enStreaming
        case .de: return store.deStreaming.isEmpty ? nil : store.deStreaming
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, col: Column) {
        // Prefer the streaming bubble when present (it's the
        // visual cursor); fall back to the last finalised
        // segment.
        let target: AnyHashable
        if streamingPartial(for: col) != nil {
            target = "\(col.rawValue)-streaming"
        } else if let lastID = segments(for: col).last?.id {
            target = lastID
        } else {
            return
        }
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(target, anchor: .bottom)
        }
    }
}

// MARK: - Preview

#Preview {
    let store = MeetingTranscriptStore()
    let id1 = UUID()
    let id2 = UUID()
    store.appendChineseSegment(text: "我们今天讨论汽车电子的供应链。", segUUID: id1)
    store.appendEnglishDelta("We're discussing the automotive electronics supply chain today.")
    store.finalizeEnglishSegment(segUUID: id1)
    store.appendGermanDelta("Wir besprechen heute die Lieferkette der Automobilelektronik.")
    store.finalizeGermanSegment(segUUID: id1)
    store.appendChineseSegment(text: "请提供 IGBT 模块的报价。", segUUID: id2)
    store.appendEnglishDelta("Please provide a quote for the IGBT module.")
    return MeetingTranscriptView(store: store)
        .frame(width: 1000, height: 700)
}
