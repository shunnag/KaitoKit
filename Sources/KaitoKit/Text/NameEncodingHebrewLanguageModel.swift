import Foundation

/// The Hebrew letters at Windows-1255 E0...FA map to lowercase Cyrillic letters in Windows-1251.
/// Compare the two spellings only when both codecs survived the normal scoring pass.
enum NameEncodingHebrewLanguageModel {
    static func preferredIndex(in ranked: [NameEncodingScorer.Result], language: String?) -> Int? {
        guard let top = ranked.first, top.byteCount >= 4, !top.string.isEmpty else { return nil }
        let leadingCodec = NameEncodingCandidates.all[top.candidateIndex]
        guard top.candidateIndex == NameEncodingCandidates.windows1251Index,
              language.map({ !leadingCodec.languages.contains($0) }) ?? true,
              let index = ranked.firstIndex(where: { $0.candidateIndex == NameEncodingCandidates.windows1255Index }),
              top.score - ranked[index].score <= NameEncodingScorer.Tuning.cyrillicAlphabetTieThreshold,
              stronglyFavorsHebrew(ranked[index].string) else { return nil }
        return index
    }

    /// Each table compares Hebrew with one whole-name alternative. A single plausible
    /// Cyrillic language vetoes the promotion. The cutoff is approximately 100:1 on the
    /// training model, not a probability of correct decoding on arbitrary filenames.
    static func stronglyFavorsHebrew(_ text: String) -> Bool {
        let alphabetSize = 29
        let end = 28
        let scalars = text.unicodeScalars
        guard scalars.prefix(NameEncodingScorer.Tuning.scoringScalarLimit + 1).count <= NameEncodingScorer.Tuning.scoringScalarLimit else { return false }
        var transitions = [Int]()
        var previous = 0
        var run = 0
        var longestRun = 0
        for scalar in scalars {
            if (0x05D0...0x05EA).contains(scalar.value) {
                let letter = Int(scalar.value - 0x05D0) + 1
                transitions.append(previous * alphabetSize + letter)
                previous = letter
                run += 1
                longestRun = max(longestRun, run)
            } else {
                guard scalar.isASCII else { return false }
                if previous != 0 { transitions.append(previous * alphabetSize + end) }
                previous = 0
                run = 0
            }
        }
        guard longestRun >= 4 else { return false }
        if previous != 0 { transitions.append(previous * alphabetSize + end) }
        let tableSize = alphabetSize * alphabetSize
        for offset in stride(from: 0, to: logRatios.count, by: tableSize) {
            var score = 0
            for transition in transitions { score += Int(Int8(bitPattern: logRatios[offset + transition])) }
            if score < 19 { return false }
        }
        return true
    }
}
