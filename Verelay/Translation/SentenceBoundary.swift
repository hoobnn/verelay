import Foundation

/// Where one spoken sentence ends, for services that stream text without
/// saying so (Gemini) or that cut finer than a sentence (Doubao).
nonisolated enum SentenceBoundary {
    private static let cjkTerminators: Set<Character> = ["。", "？", "！", "｡"]
    private static let terminators: Set<Character> = [".", "?", "!", "؟", "।"]
    private static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "）", "」", "』", "]", "】", "»"]
    /// Words whose full stop does not end a sentence.
    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "vs", "e.g", "i.e", "approx", "dept",
    ]

    /// Whether `text` finishes a sentence.
    static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = ends(in: trimmed).last else { return false }
        return last == trimmed.endIndex
    }

    /// The index just past every sentence in `text`, closing quotes included.
    ///
    /// A Latin full stop counts only before a space or the end of the text,
    /// so "3.5" and "a.m" stay whole, and not after an initial or a title.
    static func ends(in text: String) -> [String.Index] {
        var result: [String.Index] = []
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let isCJK = cjkTerminators.contains(character)
            guard isCJK || terminators.contains(character) else {
                index = text.index(after: index); continue
            }
            let mark = index
            var end = text.index(after: index)
            while end < text.endIndex,
                  cjkTerminators.contains(text[end]) || terminators.contains(text[end])
                    || closers.contains(text[end]) {
                end = text.index(after: end)
            }
            index = end
            if !isCJK, end < text.endIndex, !text[end].isWhitespace, !isIdeographic(text[end]) { continue }
            if character == ".", isAbbreviation(text[..<mark]) { continue }
            result.append(end)
        }
        return result
    }

    private static func isAbbreviation(_ before: Substring) -> Bool {
        let word = before.reversed().prefix { !$0.isWhitespace }.reversed()
        guard let first = word.first else { return false }
        // "J. Smith", "U.S. market": a lone capital, or capitals with stops.
        let letters = word.filter { $0 != "." }
        if first.isUppercase, letters.allSatisfy(\.isUppercase),
           letters.count == 1 || word.contains(".") {
            return String(word) != "I"
        }
        return abbreviations.contains(String(word).lowercased())
    }

    /// Roughly how much is said, on a scale comparable across languages: one
    /// Chinese character is 1, one spaced word 1.5.
    static func weight(of text: some StringProtocol) -> Double {
        var total = 0.0
        var inWord = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: total += 1; inWord = false
            case 0x3040...0x30FF: total += 0.5; inWord = false
            case 0xAC00...0xD7AF: total += 0.6; inWord = false
            default:
                if CharacterSet.alphanumerics.contains(scalar) {
                    if !inWord { total += 1.5 }
                    inWord = true
                } else if scalar != "'" && scalar != "’" {
                    inWord = false
                }
            }
        }
        return total
    }

    /// Joins two stretches of one utterance, with a space only where the
    /// script uses one and neither side brought its own.
    static func join(_ first: String, _ second: String) -> String {
        guard let last = first.last else { return second }
        guard let next = second.first else { return first }
        if last.isWhitespace || next.isWhitespace || isIdeographic(last) || isIdeographic(next) {
            return first + second
        }
        return first + " " + second
    }

    private static func isIdeographic(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        // CJK punctuation, kana, ideographs and full-width forms. Hangul is
        // left out: Korean puts spaces between words.
        return (0x3000...0x30FF).contains(value) || (0x3400...0x9FFF).contains(value)
            || (0xFF00...0xFFEF).contains(value)
    }
}
