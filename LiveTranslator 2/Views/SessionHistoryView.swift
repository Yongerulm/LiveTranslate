import SwiftUI
import UIKit

struct SessionHistoryView: View {
    @ObservedObject var viewModel: TranslationViewModel
    @State private var searchText = ""

    private var filteredSessions: [ConversationSession] {
        guard !searchText.isEmpty else { return viewModel.savedSessions }
        return viewModel.savedSessions.filter { session in
            session.title.localizedCaseInsensitiveContains(searchText)
            || session.spokenInput.localizedCaseInsensitiveContains(searchText)
            || session.translation.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if filteredSessions.isEmpty {
                    ContentUnavailableView(
                        "No Transcripts",
                        systemImage: "text.bubble",
                        description: Text("Completed translation sessions will appear here.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(filteredSessions) { session in
                        NavigationLink {
                            SessionDetailView(
                                session: session,
                                viewModel: viewModel
                            )
                        } label: {
                            SessionRowView(session: session)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                viewModel.deleteSavedSession(session)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Transcripts")
            .searchable(text: $searchText, prompt: "Search transcripts")
            .scrollContentBackground(.hidden)
            .background(Constants.Colors.background)
            .onAppear {
                viewModel.reloadSavedSessions()
            }
        }
    }
}

// MARK: - Row

private struct SessionRowView: View {
    let session: ConversationSession

    private var outputLanguage: TranslationLanguage {
        TranslationLanguage.language(for: session.outputLanguageCode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(session.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if session.cachedSummary != nil {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .foregroundColor(Constants.Colors.accent)
                }
            }

            Text(session.translation.isEmpty ? session.spokenInput : session.translation)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            HStack(spacing: 8) {
                Label(session.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                Label(session.durationText, systemImage: "clock")
                Label("\(outputLanguage.flag) \(outputLanguage.name)", systemImage: "globe")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Detail

private struct SessionDetailView: View {
    let session: ConversationSession
    @ObservedObject var viewModel: TranslationViewModel

    @State private var summary: MeetingSummary?
    @State private var isLoadingSummary = false
    @State private var summarySource: SummarySource = .unknown
    @State private var showExportSheet = false
    @State private var exportPayload: ExportPayload?
    @State private var copyToast: String?

    private enum SummarySource {
        case unknown, cached, fresh
    }

    private var outputLanguage: TranslationLanguage {
        TranslationLanguage.language(for: session.outputLanguageCode)
    }

    private var hasOriginal: Bool {
        !session.spokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasPinyin: Bool {
        !session.pinyinInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasTranslation: Bool {
        !session.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                detailHeader
                summarySection
                transcriptSection
                exportSection
            }
            .padding(Constants.Layout.padding)
        }
        .background(Constants.Colors.background.ignoresSafeArea())
        .navigationTitle("Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if let toast = copyToast {
                CopyToast(text: toast)
                    .padding(.bottom, 32)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task {
            await loadSummary(forceRegenerate: false)
        }
        .sheet(item: $exportPayload) { payload in
            ActivityShareSheet(items: payload.items)
        }
    }

    // MARK: - Header

    private var detailHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(session.title)
                .font(.title2.weight(.semibold))
                .foregroundColor(Constants.Colors.textPrimary)

            HStack(spacing: 10) {
                MetadataChip(icon: "calendar", text: session.date.formatted(date: .abbreviated, time: .shortened))
                MetadataChip(icon: "clock", text: session.durationText)
                MetadataChip(icon: "globe", text: "\(outputLanguage.flag) \(outputLanguage.name)")
            }
        }
    }

    // MARK: - Summary

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AI Meeting Summary", systemImage: "sparkles")
                    .font(.headline)
                    .foregroundColor(Constants.Colors.textPrimary)

                Spacer()

                if let summary {
                    Text(summary.conversationType.uppercased())
                        .font(.caption2.bold())
                        .foregroundColor(Constants.Colors.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Constants.Colors.accent.opacity(0.15))
                        .cornerRadius(6)
                }
            }

            if let summary {
                Text(summary.executiveSummary)
                    .font(.subheadline)
                    .foregroundColor(Constants.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                SummaryBulletGroup(title: "Action Items", icon: "checklist", items: summary.actionItems)
                SummaryBulletGroup(title: "Decisions", icon: "checkmark.seal", items: summary.decisions)
                SummaryBulletGroup(title: "Risks", icon: "exclamationmark.triangle", items: summary.risks)
                SummaryBulletGroup(title: "Next Steps", icon: "arrow.forward.circle", items: summary.nextSteps)

                HStack(spacing: 12) {
                    Button {
                        copyToClipboard(MeetingSummaryService.shared.markdownExport(for: session, summary: summary), label: "Summary copied")
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        Task { await loadSummary(forceRegenerate: true) }
                    } label: {
                        Label("Regenerate", systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isLoadingSummary)
                }

                if summarySource == .cached {
                    Text("Loaded from cache · tap Regenerate to refresh")
                        .font(.caption2)
                        .foregroundColor(Constants.Colors.textSecondary)
                }
            } else if isLoadingSummary {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(Constants.Colors.accent)
                    Text("Generating summary…")
                        .font(.caption)
                        .foregroundColor(Constants.Colors.textSecondary)
                }
            } else {
                Text("No summary available.")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
            }
        }
        .padding()
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: Constants.Layout.cardCornerRadius)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(Constants.Layout.cardCornerRadius)
    }

    // MARK: - Transcript sections (dynamic)

    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Transcript", systemImage: "text.alignleft")
                    .font(.headline)
                    .foregroundColor(Constants.Colors.textPrimary)
                Spacer()
                Button {
                    copyToClipboard(transcriptPlainText(), label: "Transcript copied")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if hasOriginal {
                TranscriptCardView(
                    flag: "🎙",
                    title: "ORIGINAL",
                    text: session.spokenInput,
                    placeholder: "No input transcript saved.",
                    isActive: false
                )
            }

            if hasPinyin {
                TranscriptCardView(
                    flag: "拼",
                    title: "PINYIN",
                    text: session.pinyinInput,
                    placeholder: "No Pinyin saved.",
                    isActive: false
                )
            }

            if hasTranslation {
                TranscriptCardView(
                    flag: outputLanguage.flag,
                    title: "\(outputLanguage.name.uppercased()) TRANSLATION",
                    text: session.translation,
                    placeholder: "No translation saved.",
                    isActive: false
                )
            }

            if !hasOriginal && !hasPinyin && !hasTranslation {
                Text("No transcript content was saved for this session.")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Export

    private var exportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Export", systemImage: "square.and.arrow.up")
                .font(.headline)
                .foregroundColor(Constants.Colors.textPrimary)

            HStack(spacing: 10) {
                Button {
                    exportPayload = ExportPayload(items: [transcriptPlainText()])
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "doc.plaintext")
                        Text("TXT").font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Export transcript as plain text")
                .accessibilityHint("Opens the share sheet with a plain text version of this session")

                Button {
                    let md: String
                    if let summary {
                        md = MeetingSummaryService.shared.markdownExport(for: session, summary: summary)
                    } else {
                        md = MeetingSummaryService.shared.markdownExport(
                            for: session,
                            summary: MeetingSummaryService.shared.generateSummarySync(for: session)
                        )
                    }
                    exportPayload = ExportPayload(items: [md])
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "doc.richtext")
                        Text("Markdown").font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Export transcript as Markdown")
                .accessibilityHint("Opens the share sheet with a Markdown document, including the AI summary if available")

                Button {
                    if let pdfURL = buildPDFExport() {
                        exportPayload = ExportPayload(items: [pdfURL])
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "doc.fill")
                        Text("PDF").font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Export transcript as PDF")
                .accessibilityHint("Opens the share sheet with a formatted PDF document")
            }
        }
        .padding()
        .background(Constants.Colors.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: Constants.Layout.cardCornerRadius)
                .stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .cornerRadius(Constants.Layout.cardCornerRadius)
    }

    // MARK: - Actions

    private func loadSummary(forceRegenerate: Bool) async {
        guard !isLoadingSummary else { return }
        isLoadingSummary = true

        // If we have a cache and the user isn't forcing regeneration, prefer it.
        if !forceRegenerate,
           let cached = session.cachedSummary,
           session.cachedSummaryPromptVersion == Constants.Prompts.promptVersion {
            summary = cached
            summarySource = .cached
            isLoadingSummary = false
            return
        }

        let generated = await MeetingSummaryService.shared.generateSummary(
            for: session,
            customInstructions: viewModel.summaryCustomInstructions,
            forceRegenerate: forceRegenerate
        )
        await MainActor.run {
            self.summary = generated
            self.summarySource = .fresh
            self.isLoadingSummary = false
            self.viewModel.cacheSummary(generated, for: session)
        }
    }

    private func copyToClipboard(_ text: String, label: String) {
        UIPasteboard.general.string = text
        withAnimation(.easeInOut(duration: 0.2)) {
            copyToast = label
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    copyToast = nil
                }
            }
        }
    }

    private func transcriptPlainText() -> String {
        var parts: [String] = [
            "\(session.title)",
            "Date: \(session.date.formatted(date: .complete, time: .shortened))",
            "Duration: \(session.durationText)",
            "Languages: \(session.inputLanguageDescription) → \(outputLanguage.name)",
            ""
        ]
        if hasOriginal {
            parts.append("--- ORIGINAL ---")
            parts.append(session.spokenInput)
            parts.append("")
        }
        if hasPinyin {
            parts.append("--- PINYIN ---")
            parts.append(session.pinyinInput)
            parts.append("")
        }
        if hasTranslation {
            parts.append("--- \(outputLanguage.name.uppercased()) TRANSLATION ---")
            parts.append(session.translation)
            parts.append("")
        }
        return parts.joined(separator: "\n")
    }

    private func buildPDFExport() -> URL? {
        let pageSize = CGSize(width: 612, height: 792) // US Letter @ 72dpi
        let margin: CGFloat = 48
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pageSize))

        let title = session.title
        let body = transcriptPlainText() + (summary.map { "\n\n=== AI SUMMARY ===\n\n" + MeetingSummaryService.shared.markdownExport(for: session, summary: $0) } ?? "")

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
            .foregroundColor: UIColor.label
        ]
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 12),
            .foregroundColor: UIColor.label
        ]

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeechKey-\(session.id.uuidString.prefix(8)).pdf")

        do {
            try renderer.writePDF(to: url) { context in
                context.beginPage()
                let titleSize = (title as NSString).boundingRect(
                    with: CGSize(width: pageSize.width - 2 * margin, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin],
                    attributes: titleAttrs,
                    context: nil
                )
                (title as NSString).draw(
                    in: CGRect(x: margin, y: margin, width: pageSize.width - 2 * margin, height: titleSize.height),
                    withAttributes: titleAttrs
                )

                let bodyRect = CGRect(
                    x: margin,
                    y: margin + titleSize.height + 20,
                    width: pageSize.width - 2 * margin,
                    height: pageSize.height - margin * 2 - titleSize.height - 20
                )
                (body as NSString).draw(
                    with: bodyRect,
                    options: [.usesLineFragmentOrigin],
                    attributes: bodyAttrs,
                    context: nil
                )
            }
            return url
        } catch {
            return nil
        }
    }
}

// MARK: - Sub-components

private struct MetadataChip: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption)
                .lineLimit(1)
        }
        .foregroundColor(Constants.Colors.textSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Constants.Colors.cardBackground)
        .overlay(
            Capsule().stroke(Constants.Colors.cardBorder, lineWidth: 1)
        )
        .clipShape(Capsule())
    }
}

private struct SummaryBulletGroup: View {
    let title: String
    let icon: String
    let items: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundColor(Constants.Colors.textSecondary)
                Text(title.uppercased())
                    .font(.caption.weight(.bold))
                    .foregroundColor(Constants.Colors.textSecondary)
                    .tracking(0.5)
            }

            if items.isEmpty {
                Text("None captured")
                    .font(.caption)
                    .foregroundColor(Constants.Colors.textSecondary.opacity(0.7))
            } else {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.caption.bold())
                            .foregroundColor(Constants.Colors.accent)
                        Text(item)
                            .font(.caption)
                            .foregroundColor(Constants.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

private struct CopyToast: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
            Text(text)
                .font(.caption.weight(.semibold))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .cornerRadius(12)
        .shadow(radius: 8)
    }
}

private struct ExportPayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
