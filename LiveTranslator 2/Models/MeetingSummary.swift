import Foundation

struct MeetingSummary: Codable, Equatable {
    var executiveSummary: String
    var actionItems: [String]
    var decisions: [String]
    var risks: [String]
    var nextSteps: [String]
    var conversationType: String
}
