import Foundation

/// A filename codec, including encodings without a Foundation identifier.
public enum ArchiveNameEncoding: Equatable, Sendable {
    case foundation(String.Encoding)
    case tcvn3

    public var foundationEncoding: String.Encoding? {
        guard case let .foundation(value) = self else { return nil }
        return value
    }

    // TCVN 5712:1993, Appendix, Table 3 (VN3). A middle dot marks an unassigned cell.
    // Filenames have no font information for recovering font-specific capitalized vowels.
    static let tcvn3High = (
        " ĂÂÊÔƠƯĐăâêôơưđ·" +
        "·····àảãáạ·ằẳẵắ·" +
        "······ặầẩẫấậè·ẻẽ" +
        "éẹềểễếệìỉ···ĩíịò" +
        "·ỏõóọồổỗốộờởỡớợù" +
        "·ủũúụừửữứựỳỷỹýỵ·"
    ).unicodeScalars.map { $0.value == 0xB7 ? nil : $0.value }

    static func tcvn3Scalar(_ byte: UInt8) -> UInt32? {
        if byte < 128 { return UInt32(byte) }
        guard byte >= 160 else { return nil }
        return tcvn3High[Int(byte) - 160]
    }
}

/// The selected codec, decoded text and strength of the available evidence.
public struct ArchiveNameDetection: Sendable {
    public let nameEncoding: ArchiveNameEncoding
    public let string: String
    public let confidence: Double
    public var encoding: String.Encoding? { nameEncoding.foundationEncoding }

    init(_ nameEncoding: ArchiveNameEncoding, _ string: String, _ confidence: Double) {
        self.nameEncoding = nameEncoding
        self.string = string
        self.confidence = confidence
    }
}
