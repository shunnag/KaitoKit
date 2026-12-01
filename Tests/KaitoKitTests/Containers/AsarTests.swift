import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

final class AsarTests: XCTestCase {
    private func appendLE32(_ v: UInt32, to data: inout Data) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }

    private func buildAsar(headerJSON: [String: Any], payload: Data) throws -> Data {
        let jsonData = try JSONSerialization.data(withJSONObject: headerJSON, options: [.sortedKeys])
        let alignedJSON = (jsonData.count + 3) & ~3
        let headerPayloadSize = UInt32(4 + alignedJSON)
        let headerPickleTotalSize = UInt32(4 + headerPayloadSize)

        var out = Data()
        appendLE32(4, to: &out)                     // sizePickle.payloadSize
        appendLE32(headerPickleTotalSize, to: &out) // sizePickle.value
        appendLE32(headerPayloadSize, to: &out)     // headerPickle.payloadSize
        appendLE32(UInt32(jsonData.count), to: &out)// string length
        out.append(jsonData)
        if alignedJSON > jsonData.count {
            out.append(Data(repeating: 0, count: alignedJSON - jsonData.count))
        }
        out.append(payload)
        return out
    }

    func testReadsFilesDirectoriesSymlinksIntegrityAndUnpackedEntries() throws {
        let hello = Data("console.log('hello electron');\n".utf8)
        let script = Data("#!/bin/sh\necho hi\n".utf8)
        let helloSHA = SHA256.hash(data: hello).map { String(format: "%02x", $0) }.joined()
        var payload = Data()
        let helloOffset = payload.count
        payload.append(hello)
        let scriptOffset = payload.count
        payload.append(script)

        let header: [String: Any] = [
            "files": [
                "package.json": [
                    "size": hello.count,
                    "offset": String(helloOffset),
                    "integrity": ["algorithm": "SHA256", "hash": helloSHA]
                ],
                "bin": [
                    "files": [
                        "run.sh": [
                            "size": script.count,
                            "offset": String(scriptOffset),
                            "executable": true
                        ],
                        "empty.txt": [
                            "size": 0,
                            "offset": String(payload.count)
                        ],
                        "native.node": [
                            "size": 4096,
                            "unpacked": true
                        ],
                        "alias.sh": [
                            "link": "run.sh"
                        ]
                    ]
                ]
            ]
        ]

        let archive = try buildAsar(headerJSON: header, payload: payload)
        XCTAssertEqual(try FormatDetector.detect(data: archive), .asar)

        let reader = try ArchiveReader.open(data: archive)
        XCTAssertEqual(reader.format, .asar)
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })

        XCTAssertEqual(try reader.read(XCTUnwrap(byName["package.json"])), hello)
        XCTAssertEqual(byName["bin/"]?.kind, .directory)
        XCTAssertEqual(byName["bin/run.sh"]?.posixPermissions, 0o755)
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["bin/run.sh"])), script)
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["bin/empty.txt"])), Data())
        XCTAssertEqual(byName["bin/alias.sh"]?.kind, .symlink)
        XCTAssertEqual(byName["bin/alias.sh"]?.formatSpecific["linkPath"], "run.sh")

        let unpacked = try XCTUnwrap(byName["bin/native.node"])
        XCTAssertEqual(unpacked.formatSpecific["unpacked"], "true")
        XCTAssertNotNil(unpacked.formatSpecific["unsupported"])
        XCTAssertThrowsError(try reader.read(unpacked)) { error in
            guard case KaitoError.unsupportedMethod = error else { return XCTFail("Expected unsupportedMethod, got \(error)") }
        }

        // reopen works and matches
        let reopened = try reader.reopen()
        XCTAssertEqual(reopened.entries, reader.entries)
        XCTAssertEqual(try reopened.read(XCTUnwrap(byName["package.json"])), hello)

        // Integrity checksum mismatch caught
        var corrupted = archive
        corrupted[corrupted.count - script.count - 1] ^= 0xFF
        let badReader = try ArchiveReader.open(data: corrupted)
        XCTAssertThrowsError(try badReader.read(XCTUnwrap(badReader.entries.first { $0.name == "package.json" }))) { error in
            guard case KaitoError.checksumMismatch = error else { return XCTFail("Expected checksumMismatch, got \(error)") }
        }
    }
}
