extension NameEncodingScorer {
    /// A run absent from CLDR is weak evidence on its own. Count different missing
    /// transitions and require them to explain at least half of all Thai pairs.
    static func chineseOverThai(_ ranked: [Result], sample: () -> [UInt8]?) -> Int? {
        guard let first = ranked.first,
              first.candidateIndex == NameEncodingCandidates.cp874Index,
              let index = ranked.firstIndex(where: { NameEncodingCandidates.all[$0.candidateIndex].form == .gb18030 }),
              first.score - ranked[index].score < Tuning.hanTieThreshold,
              let bytes = sample(), (8...Tuning.scoringScalarLimit).contains(bytes.count) else { return nil }
        let alternative = ranked[index]
        let thai = first.string.isEmpty ? NameEncodingCandidates.all[first.candidateIndex].decode(bytes) : first.string
        let chinese = alternative.string.isEmpty ? NameEncodingCandidates.all[alternative.candidateIndex].decode(bytes) : alternative.string
        guard let thai, let chinese else { return nil }
        var ideographs = 0
        for scalar in chinese.unicodeScalars {
            if script(scalar.value) == .han { ideographs += 1 }
            else if !(32...126).contains(scalar.value) { return nil }
        }
        guard ideographs >= 4 else { return nil }
        var previous: Int?
        var count = 0
        var missing = Set<UInt16>()
        for scalar in thai.unicodeScalars {
            let value = scalar.value
            guard (0x0e01...0x0e3a).contains(value) || (0x0e40...0x0e4e).contains(value) else {
                previous = nil
                continue
            }
            let current = Int(value - 0x0e00)
            if let previous {
                count += 1
                let row = ThaiAnnotationPairs.rows[previous]
                let bits = current < 64 ? row.0 : row.1
                if bits & (1 << (current % 64)) == 0 {
                    missing.insert(UInt16(previous << 8 | current))
                }
            }
            previous = current
        }
        guard missing.count >= 3, missing.count * 2 >= count else { return nil }
        return index
    }
}
