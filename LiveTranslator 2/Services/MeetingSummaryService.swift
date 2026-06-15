import Foundation

/// Generates a structured summary from a saved transcript.
///
/// Two backends, in priority order:
///   1. **OpenAI Chat Completions** (gpt-4o-mini, JSON mode). Used when an
///      API key is configured. Produces real LLM-quality summaries and
///      respects the user's optional custom instructions from Settings.
///   2. **Heuristic keyword extraction** (regex + sentence matching). Used
///      as a fallback if the API call fails, times out, or no API key is
///      available. Keeps the feature working offline.
final class MeetingSummaryService {
    static let shared = MeetingSummaryService()

    private init() {}

    // MARK: - Public API

    /// Generate a summary for the given session. If a non-empty
    /// `customInstructions` string is provided it gets appended to the
    /// default system prompt so the model focuses on what the user cares
    /// about.
    ///
    /// `forceRegenerate=true` bypasses any cached summary on the session.
    /// Otherwise the cached summary is returned if it exists *and* was
    /// produced with the current prompt version.
    func generateSummary(
        for session: ConversationSession,
        customInstructions: String = "",
        forceRegenerate: Bool = false
    ) async -> MeetingSummary {
        if !forceRegenerate,
           let cached = session.cachedSummary,
           session.cachedSummaryPromptVersion == Constants.Prompts.promptVersion {
            return cached
        }

        // Try the LLM path first, fall back to heuristics on any failure.
        if let apiKey = KeychainHelper.shared.getAPIKey(),
           !apiKey.isEmpty,
           let llmSummary = await generateWithOpenAI(
               session: session,
               customInstructions: customInstructions,
               apiKey: apiKey
           ) {
            return llmSummary
        }

        return await Task.detached(priority: .userInitiated) {
            Self.computeHeuristicSummary(for: session)
        }.value
    }

    /// Synchronous heuristic-only variant — handy for previews / tests.
    func generateSummarySync(for session: ConversationSession) -> MeetingSummary {
        Self.computeHeuristicSummary(for: session)
    }

    func markdownExport(for session: ConversationSession, summary: MeetingSummary) -> String {
        """
        # \(session.title)

        Date: \(session.date.formatted(date: .complete, time: .shortened))
        Duration: \(session.durationText)
        Languages: \(session.inputLanguageDescription) -> \(session.outputLanguageCode.uppercased())

        ## Executive Summary
        \(summary.executiveSummary)

        ## Action Items
        \(bulletList(summary.actionItems))

        ## Decisions
        \(bulletList(summary.decisions))

        ## Risks
        \(bulletList(summary.risks))

        ## Next Steps
        \(bulletList(summary.nextSteps))

        ## Transcript
        \(session.spokenInput)

        ## Translation
        \(session.translation)
        """
    }

    // MARK: - OpenAI backend

    private func generateWithOpenAI(
        session: ConversationSession,
        customInstructions: String,
        apiKey: String
    ) async -> MeetingSummary? {
        let transcriptForModel = transcriptSource(for: session)
        guard !transcriptForModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let systemPrompt = Self.buildSystemPrompt(customInstructions: customInstructions)
        let userPrompt = Self.buildUserPrompt(session: session, transcript: transcriptForModel)

        let request: [String: Any] = [
            "model": "gpt-4o-mini",
            "temperature": 0.2,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        guard let url = URL(string: "https://api.openai.com/v1/chat/completions"),
              let body = try? JSONSerialization.data(withJSONObject: request) else {
            return nil
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = body

        do {
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return parseOpenAIResponse(data, session: session)
        } catch {
            return nil
        }
    }

    private func parseOpenAIResponse(_ data: Data, session: ConversationSession) -> MeetingSummary? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String,
              let contentData = content.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: contentData) as? [String: Any] else {
            return nil
        }

        return MeetingSummary(
            executiveSummary: (parsed["executive_summary"] as? String)
                ?? (parsed["executiveSummary"] as? String)
                ?? "No summary returned by the model.",
            actionItems: stringArray(from: parsed, keys: ["action_items", "actionItems"]),
            decisions: stringArray(from: parsed, keys: ["decisions"]),
            risks: stringArray(from: parsed, keys: ["risks", "concerns"]),
            nextSteps: stringArray(from: parsed, keys: ["next_steps", "nextSteps"]),
            conversationType: (parsed["conversation_type"] as? String)
                ?? (parsed["conversationType"] as? String)
                ?? Self.classify(session: session)
        )
    }

    private func stringArray(from dict: [String: Any], keys: [String]) -> [String] {
        for key in keys {
            if let array = dict[key] as? [String], !array.isEmpty {
                return array
            }
            if let mixed = dict[key] as? [Any] {
                let strings = mixed.compactMap { $0 as? String }
                if !strings.isEmpty { return strings }
            }
        }
        return []
    }

    private func transcriptSource(for session: ConversationSession) -> String {
        if !session.translation.isEmpty && !session.spokenInput.isEmpty {
            return """
            Spoken (original):
            \(session.spokenInput)

            Translation (\(session.outputLanguageCode)):
            \(session.translation)
            """
        }
        return session.translation.isEmpty ? session.spokenInput : session.translation
    }

    // MARK: - Prompt construction

    private static func buildSystemPrompt(customInstructions: String) -> String {
        var prompt = Constants.Prompts.summarySystemBase
        let trimmed = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            prompt += "\n\nAdditional focus from the user (apply on top of the defaults):\n\(trimmed)"
        }
        return prompt
    }

    private static func buildUserPrompt(session: ConversationSession, transcript: String) -> String {
        """
        Conversation metadata:
          Date: \(session.date.formatted(date: .complete, time: .shortened))
          Duration: \(session.durationText)
          Output language: \(session.outputLanguageCode)

        Transcript:
        \(transcript)
        """
    }

    // MARK: - Heuristic fallback

    nonisolated private static func computeHeuristicSummary(for session: ConversationSession) -> MeetingSummary {
        let source = session.translation.isEmpty ? session.spokenInput : session.translation
        let sentences = source
            .split(whereSeparator: { ".!?。!?\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let executiveSummary = sentences.prefix(3).joined(separator: ". ")
        let actionItems = extractSentences(from: sentences, matching: ["need to", "should", "must", "follow up", "next", "action"])
        let decisions = extractSentences(from: sentences, matching: ["decided", "agreed", "confirmed", "approved"])
        let risks = extractSentences(from: sentences, matching: ["risk", "issue", "problem", "blocked", "concern"])

        return MeetingSummary(
            executiveSummary: executiveSummary.isEmpty ? "No summary could be generated from this transcript yet." : executiveSummary,
            actionItems: actionItems.isEmpty ? ["Review the transcript and assign follow-up owners."] : actionItems,
            decisions: decisions,
            risks: risks,
            nextSteps: actionItems.isEmpty ? ["Decide whether to export or enrich this transcript."] : actionItems,
            conversationType: classify(session: session)
        )
    }

    nonisolated private static func extractSentences(from sentences: [String], matching keywords: [String]) -> [String] {
        let matches = sentences.filter { sentence in
            let normalized = sentence.lowercased()
            return keywords.contains { normalized.contains($0) }
        }
        return Array(matches.prefix(5))
    }

    nonisolated private static func classify(session: ConversationSession) -> String {
        let text = "\(session.title) \(session.translation)".lowercased()
        if text.contains("decision") || text.contains("agreed") {
            return "Decision Discussion"
        }
        if text.contains("next") || text.contains("action") || text.contains("should") {
            return "Planning"
        }
        return "Conversation"
    }

    private func bulletList(_ items: [String]) -> String {
        guard !items.isEmpty else { return "- None captured" }
        return items.map { "- \($0)" }.joined(separator: "\n")
    }
}
