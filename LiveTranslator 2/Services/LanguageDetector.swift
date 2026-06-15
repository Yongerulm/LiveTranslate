import Foundation
import NaturalLanguage

/// Wraps Apple's `NLLanguageRecognizer` for the case where a translation
/// provider can't tell us what language the user just spoke. The
/// classic example is iFLYTEK IAT: its recognition session is locked to
/// one source-language family at open-time and the server never echoes
/// back "by the way the input was actually Chinese". For multilingual
/// meetings under iFLYTEK we have to derive that signal ourselves.
///
/// Design notes:
/// -------------
/// - Stateless: every call creates a fresh `NLLanguageRecognizer` and
///   tears it down after. The recognizer is cheap (~µs) compared to
///   network round-trips, so caching isn't worth the lifecycle
///   complexity.
/// - We only emit a result when confidence is above a meaningful
///   threshold. Random partial transcripts ("the", "und", "好") have
///   ambiguous detection — best to return nil than confuse the
///   auto-switch heuristic with a wrong guess.
/// - The returned code is normalized to the two-letter form the rest
///   of the pipeline uses ("en", "de", "zh"). Internally Apple uses
///   `NLLanguage` (an enum); the rawValue is the BCP-47 tag we strip
///   region from.
enum LanguageDetector {

    /// Detect the dominant language of `text`. Returns `nil` if the
    /// text is too short or the recognizer can't get above the
    /// confidence floor.
    ///
    /// Confidence threshold: 0.70. NLLanguageRecognizer is pretty
    /// confident on full sentences in unambiguous languages (typical
    /// 0.95+), and drops well below 0.5 on single common-word
    /// transcripts. 0.70 lands in the no-mans-land between those and
    /// filters out the noise.
    static func detect(_ text: String, minimumConfidence: Double = 0.70) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)

        guard let language = recognizer.dominantLanguage else { return nil }
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        let confidence = hypotheses[language] ?? 0
        guard confidence >= minimumConfidence else { return nil }

        return normalize(language)
    }

    /// Map NLLanguage codes to the short codes the rest of the app
    /// uses. Strip region info (zh-Hans → zh, en-US → en) so our
    /// provider-side language tables match.
    private static func normalize(_ language: NLLanguage) -> String {
        let raw = language.rawValue
        // NLLanguage rawValue is like "en", "de", "zh-Hans", "ja", etc.
        // Take everything before the first "-" or "_".
        if let dashIndex = raw.firstIndex(where: { $0 == "-" || $0 == "_" }) {
            return String(raw[..<dashIndex])
        }
        return raw
    }
}
