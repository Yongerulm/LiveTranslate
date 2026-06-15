import Foundation

struct ConversationSession: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var date: Date
    var duration: TimeInterval
    var inputLanguageDescription: String
    var outputLanguageCode: String
    var spokenInput: String
    var pinyinInput: String
    var translation: String
    var tags: [String]

    /// Generated AI summary, cached after first generation so we don't burn
    /// API calls every time the user opens the detail view. Reset to nil
    /// when the user taps "Regenerate" or when the prompt version moves
    /// past `cachedSummaryPromptVersion`.
    var cachedSummary: MeetingSummary? = nil

    /// Which prompt version produced `cachedSummary`. When the global
    /// `Constants.Prompts.promptVersion` changes we invalidate the cache
    /// on next view so the user gets the improved summary.
    var cachedSummaryPromptVersion: String? = nil

    var durationText: String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return "\(minutes)m \(seconds)s"
    }
}
