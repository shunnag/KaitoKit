import Foundation

/// A policy for resolving archive entry name bytes.
public enum EncodingPolicy: Sendable, Equatable {
    /// Detects an encoding, optionally biased toward an ISO language code.
    case automatic(likelyLanguage: String? = "ja")

    /// Decodes every undecorated name using one fixed encoding.
    case fixed(String.Encoding)

    /// Uses the Vietnamese TCVN 5712:1993 VN3 filename table.
    case tcvn3

    /// Accepts only UTF-8, replacing malformed input when needed.
    case utf8Only
}
