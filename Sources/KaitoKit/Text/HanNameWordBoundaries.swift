import CoreFoundation
import Foundation

enum HanNameWordBoundaries {
    private static let gb = NameEncodingCandidates.all.first { $0.form == .gb18030 }!

    private static let japaneseWords = WordTokenizer(language: "ja_JP")
    private static let chineseWords = WordTokenizer(language: "zh_CN")

    /// The same two-byte stream can form a GB title and an EUC-JP title consisting entirely of Han.
    /// A candidate with ordinary multi-ideograph words has evidence beyond its individual letters.
    static func chineseReading(of bytes: [UInt8], comparedTo japanese: String) -> ArchiveNameDetection? {
        guard bytes.count >= 8, bytes.count <= NameEncodingScorer.Tuning.scoringScalarLimit,
              hasLongHanRun(japanese),
              let chinese = gb.decode(bytes), chinese != japanese, hasLongHanRun(chinese),
              let japaneseCount = japaneseWords.compoundCount(japanese),
              let chineseCount = chineseWords.compoundCount(chinese) else { return nil }

        let commonCharacters = japaneseCount == 0 && usesOnlyFirstLevelGB(bytes)
        guard chineseCount > japaneseCount || commonCharacters else { return nil }
        return ArchiveNameDetection(gb.nameEncoding, chinese, 0.5)
    }

    private static func hasLongHanRun(_ text: String) -> Bool {
        var run = 0
        var longRun = false
        for scalar in text.unicodeScalars {
            if NameEncodingScorer.script(scalar.value) == .han {
                run += 1
                if run >= 4 { longRun = true }
            } else {
                guard (32...126).contains(scalar.value) else { return false }
                run = 0
            }
        }
        return longRun
    }

    private static func usesOnlyFirstLevelGB(_ bytes: [UInt8]) -> Bool {
        var index = 0
        while index < bytes.count {
            if bytes[index] < 128 { index += 1; continue }
            guard index + 1 < bytes.count, (0xb0...0xd7).contains(bytes[index]),
                  (0xa1...0xfe).contains(bytes[index + 1]) else { return false }
            index += 2
        }
        return true
    }

}

// Keep at most one idle tokenizer per locale. A concurrent caller can create its own;
// the lock only protects ownership transfer, never tokenization.
private final class WordTokenizer: @unchecked Sendable {
    private let locale: CFLocale
    private let lock = NSLock()
    private var idle: CFStringTokenizer?

    init(language: String) {
        locale = Locale(identifier: language) as CFLocale
    }

    func compoundCount(_ text: String) -> Int? {
        let value = text as NSString
        let range = CFRangeMake(0, value.length)
        let cached = lock.withLock {
            defer { idle = nil }
            return idle
        }
        let tokenizer: CFStringTokenizer
        if let cached {
            CFStringTokenizerSetString(cached, value as CFString, range)
            tokenizer = cached
        } else {
            guard let created = CFStringTokenizerCreate(nil, value as CFString, range,
                                                        kCFStringTokenizerUnitWord, locale) else { return nil }
            tokenizer = created
        }
        defer {
            CFStringTokenizerSetString(tokenizer, "" as CFString, CFRangeMake(0, 0))
            lock.withLock {
                if idle == nil { idle = tokenizer }
            }
        }
        var count = 0
        while CFStringTokenizerAdvanceToNextToken(tokenizer).rawValue != 0 {
            let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard token.length > 1 else { continue }
            let word = value.substring(with: NSRange(location: token.location, length: token.length))
            if word.unicodeScalars.count >= 2 && word.unicodeScalars.allSatisfy({ NameEncodingScorer.script($0.value) == .han }) {
                count += 1
            }
        }
        return count
    }
}
