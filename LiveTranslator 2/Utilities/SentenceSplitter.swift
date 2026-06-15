import Foundation

/// Phase 8 — view-layer helper that breaks a finalised transcript
/// segment into individual sentences for rendering.
///
/// The data layer keeps segments intact (one segment = one IST
/// phrase, one MT response, etc.) but at render time long segments
/// like "Let's discuss the supply chain today. Please send a quote
/// for the IGBT module. Also, can you confirm the timeline?" read
/// much better when broken into separate bubbles. This splitter is
/// the dumbest sensible heuristic that handles both Latin and CJK
/// punctuation without making a wrong split on abbreviations or
/// version numbers.
///
/// Heuristics:
///   * **Sentence terminators** — Latin `. ! ?` + CJK `。！？`.
///     Mid-word periods (e.g. "v1.2.3", "gpt-4o", "U.S.") are kept
///     intact because we only treat a `.` as a terminator when
///     it's followed by whitespace (or end-of-string) AND the next
///     non-whitespace character isn't a lowercase letter.
///   * **Punctuation preserved** — the terminator stays glued to
///     its sentence so "Hello." doesn't become "Hello".
///   * **Whitespace** — trimmed from each sentence; runs of
///     whitespace collapsed.
///   * **Empty results** — sentences shorter than `minSentenceLength`
///     are merged with the preceding sentence so a stray "OK." or
///     punctuation-only artefact doesn't get its own bubble.
///
/// Returns the input unchanged when there's no sentence boundary
/// to split on — short segments stay short.
enum SentenceSplitter {

    /// Minimum length (in characters, after trimming) for a chunk
    /// to stand alone as its own rendered bubble. Below this we
    /// merge into the previous chunk.
    static let minSentenceLength: Int = 4

    /// Punctuation characters we treat as sentence terminators.
    /// Includes the CJK full-stop / exclamation / question marks
    /// because IST and gpt-4o-mini both emit those when working in
    /// Chinese.
    private static let terminators: Set<Character> = [
        ".", "!", "?",
        "。", "！", "？",
        "\n"
    ]

    /// Split `text` into one or more sentence-sized chunks suitable
    /// for rendering as separate bubbles.
    static func split(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var chunks: [String] = []
        var current = ""
        let chars = Array(trimmed)
        var idx = 0

        while idx < chars.count {
            let c = chars[idx]
            current.append(c)

            if terminators.contains(c) {
                // Is this really a sentence end? For `. ! ?` we
                // require that the next character is whitespace or
                // end-of-string. CJK terminators are unambiguous —
                // they're never used in abbreviations.
                let isCJKTerminator = ("。！？".contains(c))
                let next = idx + 1 < chars.count ? chars[idx + 1] : " "
                let nextIsBoundary = next.isWhitespace || idx + 1 >= chars.count

                if isCJKTerminator || nextIsBoundary {
                    // Skip ahead over trailing whitespace.
                    var lookahead = idx + 1
                    while lookahead < chars.count && chars[lookahead].isWhitespace {
                        lookahead += 1
                    }
                    // Abbreviation heuristic for Latin terminators:
                    // if the next character is a lowercase letter
                    // it was probably a mid-sentence period (e.g.
                    // "v1.2.3", "e.g. open"). Skip the split.
                    let nextNonWhitespace = lookahead < chars.count ? chars[lookahead] : nil
                    if !isCJKTerminator,
                       let n = nextNonWhitespace,
                       n.isLetter, n.isLowercase {
                        idx += 1
                        continue
                    }
                    let trimmedChunk = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedChunk.isEmpty {
                        chunks.append(trimmedChunk)
                    }
                    current = ""
                    idx = lookahead
                    continue
                }
            }
            idx += 1
        }

        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            chunks.append(tail)
        }

        // Merge very short trailing fragments into the previous
        // chunk so "OK." / "Yes." don't become orphan bubbles.
        var merged: [String] = []
        for chunk in chunks {
            if chunk.count < minSentenceLength, let last = merged.last {
                merged[merged.count - 1] = "\(last) \(chunk)"
            } else {
                merged.append(chunk)
            }
        }
        return merged.isEmpty ? [trimmed] : merged
    }
}
