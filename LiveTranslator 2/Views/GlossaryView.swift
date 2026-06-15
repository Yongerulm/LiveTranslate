import SwiftUI

/// Phase 4 — Settings → Glossary CRUD screen.
///
/// Lists the user's trilingual entries with inline edit, swipe-to-
/// delete, search across all three languages, and an empty-state
/// onboarding card so first-time users understand the feature
/// before tapping the seeded examples.
///
/// Edits are applied through `GlossaryStore`'s @Published binding,
/// so the persistence + snapshot refresh fires automatically via
/// the store's debounced sink. We never call `update()` from the
/// row editor — we mutate the local row binding and the store's
/// `entries[idx] = ...` write does the work.
struct GlossaryView: View {

    @ObservedObject private var store: GlossaryStore = .shared
    @State private var searchText: String = ""
    /// Most recently added row ID — used to scroll to and focus
    /// the new row so the user can start typing immediately.
    @State private var focusedNewRowID: UUID?
    /// Phase 5A — master switch. Re-read on appear because the
    /// underlying setting is a plain UserDefaults bool, not a
    /// published property.
    @State private var glossaryEnabled: Bool = HybridModeSettings.glossaryEnabled

    var body: some View {
        List {
            // Phase 5A — master switch. Default OFF; flipping
            // on adds the glossary to every MT call (200-500 ms
            // overhead per segment). Show this even when the
            // entries array is empty so users discover the
            // feature exists.
            Section {
                Toggle(isOn: Binding(
                    get: { glossaryEnabled },
                    set: { newValue in
                        glossaryEnabled = newValue
                        HybridModeSettings.glossaryEnabled = newValue
                    }
                )) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Use glossary")
                            Text(glossaryEnabled
                                 ? "Active · adds 200-500 ms per translation"
                                 : "Off · prioritises realtime feel")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: glossaryEnabled
                              ? "character.book.closed.fill"
                              : "character.book.closed")
                            .foregroundStyle(glossaryEnabled ? Color.pink : Color.secondary)
                    }
                }
            } footer: {
                Text("Glossary entries are injected into the OpenAI MT system prompt and applied as a deterministic post-translation correction. Each lookup adds latency, so the master switch defaults to off — flip it on for meetings where terminology consistency matters.")
            }

            if store.entries.isEmpty {
                emptyStateSection
            } else {
                Section {
                    ForEach(filteredIndices, id: \.self) { idx in
                        GlossaryRowEditor(entry: $store.entries[idx])
                            .id(store.entries[idx].id)
                    }
                    .onDelete(perform: deleteRows)
                } header: {
                    Text("\(store.entries.count) entries")
                } footer: {
                    Text("Up to \(GlossaryStore.promptEntryCap) entries are sent to the model per call to keep token budget in check.")
                }
            }
        }
        .searchable(text: $searchText, prompt: "Search Chinese / English / German")
        .navigationTitle("Glossary")
        .onAppear {
            glossaryEnabled = HybridModeSettings.glossaryEnabled
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    let newID = store.addBlank()
                    focusedNewRowID = newID
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add term")
            }
        }
    }

    // MARK: - Empty state

    private var emptyStateSection: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "character.book.closed.fill")
                    .font(.largeTitle)
                    .foregroundStyle(Color.blue)
                Text("No glossary entries")
                    .font(.headline)
                Text("Add Chinese names, company terms, project codenames, or domain jargon. They'll be sent to the translator as a vocabulary block, improving consistency across the ZH → EN → DE chain.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    _ = store.addBlank()
                } label: {
                    Label("Add first term", systemImage: "plus.circle.fill")
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Filtering

    /// Indices into `store.entries` that match the current search
    /// query. Indices (not entries) so the row editor binding
    /// `$store.entries[idx]` writes back to the canonical store.
    private var filteredIndices: [Int] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Array(store.entries.indices)
        }
        let needle = trimmed.lowercased()
        return store.entries.indices.filter { idx in
            let e = store.entries[idx]
            return e.zh.lowercased().contains(needle)
                || e.en.lowercased().contains(needle)
                || e.de.lowercased().contains(needle)
                || e.aliases.lowercased().contains(needle)
                || e.notes.lowercased().contains(needle)
        }
    }

    // MARK: - Mutations

    private func deleteRows(at offsets: IndexSet) {
        let filtered = filteredIndices
        // Map filtered offsets back to canonical indices, then
        // delete by ID (delete-by-index breaks if we walk in
        // ascending order and shift).
        let idsToDelete = offsets.compactMap { offset -> UUID? in
            let canonicalIndex = filtered[offset]
            return store.entries.indices.contains(canonicalIndex)
                ? store.entries[canonicalIndex].id
                : nil
        }
        for id in idsToDelete {
            store.delete(id)
        }
    }
}

// MARK: - Row editor

/// Single-row editor used by the list. Two-column compact layout
/// per language because three side-by-side text fields on iPhone
/// portrait don't have enough horizontal room for Chinese
/// characters to breathe. Each language gets its own row.
private struct GlossaryRowEditor: View {

    @Binding var entry: GlossaryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledField(flag: "🇨🇳", placeholder: "中文",     text: $entry.zh)
            LabeledField(flag: "🇬🇧", placeholder: "English", text: $entry.en)
            LabeledField(flag: "🇩🇪", placeholder: "Deutsch", text: $entry.de)
            // Comma-separated ASR variants. Used both as a prompt
            // hint and as a deterministic post-MT find/replace
            // pass — see GlossaryStore for the rules.
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "ear.trianglebadge.exclamationmark")
                    .foregroundStyle(.orange)
                    .font(.caption)
                    .frame(width: 24, alignment: .leading)
                TextField("Aliases (e.g. 'Max, Marques')", text: $entry.aliases)
                    .font(.caption)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .foregroundStyle(.primary)
            }
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "note.text")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                    .frame(width: 24, alignment: .leading)
                TextField("Notes (e.g. 'VP Power Electronics UAES')", text: $entry.notes, axis: .vertical)
                    .font(.caption)
                    .lineLimit(1...3)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct LabeledField: View {
    let flag: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Text(flag)
                .font(.callout)
                .frame(width: 24, alignment: .leading)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        GlossaryView()
    }
}
