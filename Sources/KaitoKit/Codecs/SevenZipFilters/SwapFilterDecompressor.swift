import Foundation

// IDs: 7-Zip DOC/Methods.txt, 02 03 02 / 02 03 04.
// Complete 2/4-byte units reverse byte order; a final partial unit is copied.
// The tail rule is independently checked against 7zz 26.03 fixtures.
// Failures are not latched: after `read(into:)` throws, the state is unspecified
// and the instance must be discarded.
final class SwapFilterDecompressor: Decompressor {
    private var stream: SevenZipFilterBuffer
    private let width: Int

    init(input: any Decompressor, width: Int, expectedSize: UInt64) throws {
        guard width == 2 || width == 4 else { throw KaitoError.malformed("invalid Swap unit size") }
        self.width = width
        stream = SevenZipFilterBuffer(input: input, expectedSize: expectedSize, label: "Swap")
    }

    var isFinished: Bool { stream.isFinished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try stream.read(into: buffer) { bytes, _ in
            let complete = bytes.count & ~(width - 1)
            var index = 0
            while index <= complete - 8 {
                let group = bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self)
                let swapped: UInt64
                if width == 2 {
                    let mask: UInt64 = 0x00FF_00FF_00FF_00FF
                    swapped = ((group & mask) << 8) | ((group >> 8) & mask)
                } else {
                    swapped = (group.byteSwapped << 32) | (group.byteSwapped >> 32)
                }
                bytes.storeBytes(of: swapped, toByteOffset: index, as: UInt64.self)
                index &+= 8
            }
            if width == 2 {
                while index < complete {
                    let value = bytes.loadUnaligned(fromByteOffset: index, as: UInt16.self)
                    bytes.storeBytes(of: value.byteSwapped, toByteOffset: index, as: UInt16.self)
                    index &+= 2
                }
            } else {
                while index < complete {
                    let value = bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self)
                    bytes.storeBytes(of: value.byteSwapped, toByteOffset: index, as: UInt32.self)
                    index &+= 4
                }
            }
            return complete
        }
    }
}
