import Darwin

/// Copies a previously validated LZ match into the caller buffer and the
/// power-of-two history window.
///
/// Test and baseline support: no decoder in Sources calls it. LZWindowCopyTests,
/// LHAStaticHuffmanDecoderTests and the frozen R3BaselineRAR29Decoder do; the
/// decoders use `copyLZMatch` per match and `appendLZHistory` per output batch.
///
/// Token decoders validate the distance, remaining length, and output bounds
/// before entering their symbol loops. Keeping those checks at the token
/// boundary lets this shared primitive use wrapping arithmetic without a
/// throwing access in the hot path. The initial period is staged into the
/// caller buffer before the ring is updated, preserving forward-overlap LZSS
/// semantics even when either side wraps.
@inline(__always)
func copyLZMatchThroughWindow(
    window: UnsafeMutablePointer<UInt8>,
    windowMask: Int,
    windowPosition: inout Int,
    distance: Int,
    remaining: inout Int,
    output: UnsafeMutablePointer<UInt8>,
    outputPosition: inout Int,
    outputLimit: Int
) {
    let windowCount = windowMask &+ 1
    // One invocation mirrors at most one full turn of the ring. Callers keep
    // `remaining` and invoke us again, avoiding a multi-wrap raw copy when a
    // match is larger than the dictionary.
    let count = min(
        remaining,
        min(outputLimit &- outputPosition, windowCount)
    )
    guard count > 0 else { return }

    let destination = output.advanced(by: outputPosition)

    copyLZMatch(
        window: window, windowMask: windowMask, windowPosition: windowPosition,
        distance: distance, output: destination, outputPosition: 0, count: count
    )
    appendLZHistory(
        window: window, windowMask: windowMask, windowPosition: &windowPosition,
        output: destination, count: count
    )
    outputPosition &+= count
    remaining &-= count
}

@inline(__always)
func appendLZHistory(
    window: UnsafeMutablePointer<UInt8>, windowMask: Int, windowPosition: inout Int,
    output: UnsafePointer<UInt8>, count: Int
) {
    let windowCount = windowMask &+ 1
    let keep = min(count, windowCount)
    let start = count &- keep
    let slot = (windowPosition &+ start) & windowMask
    let first = min(keep, windowCount &- slot)
    window.advanced(by: slot).update(from: output.advanced(by: start), count: first)
    if first < keep {
        window.update(from: output.advanced(by: start &+ first), count: keep &- first)
    }
    windowPosition = (windowPosition &+ count) & windowMask
}

@inline(__always)
private func copyLZEnds<Word: FixedWidthInteger & BitwiseCopyable>(
    from source: UnsafeRawPointer, to destination: UnsafeMutableRawPointer, count: Int, as: Word.Type
) {
    let last = count &- MemoryLayout<Word>.size
    let firstWord = source.loadUnaligned(as: Word.self)
    let lastWord = source.loadUnaligned(fromByteOffset: last, as: Word.self)
    destination.storeBytes(of: firstWord, as: Word.self)
    destination.storeBytes(of: lastWord, toByteOffset: last, as: Word.self)
}

@inline(__always)
func copyLZSpan(from source: UnsafePointer<UInt8>, to destination: UnsafeMutablePointer<UInt8>, count: Int) {
    if count > 16 {
        destination.update(from: source, count: count)
    } else if count >= 8 {
        copyLZEnds(from: source, to: destination, count: count, as: UInt64.self)
    } else if count >= 4 {
        copyLZEnds(from: source, to: destination, count: count, as: UInt32.self)
    } else if count >= 2 {
        copyLZEnds(from: source, to: destination, count: count, as: UInt16.self)
    } else if count == 1 {
        destination[0] = source[0]
    }
}

@inline(__always)
func copyLZMatchFillingBuffer<Block: SIMD & BitwiseCopyable>(
    window: UnsafePointer<UInt8>, windowMask: Int, windowPosition: Int,
    distance: Int, output: UnsafeMutablePointer<UInt8>, outputPosition: Int,
    count: Int, outputLimit: Int, block: Block.Type
) where Block.Scalar == UInt8 {
    let width = MemoryLayout<Block>.size
    if count <= width, distance >= width, distance <= outputPosition,
       outputLimit - outputPosition >= width {
        let source = UnsafeRawPointer(output.advanced(by: outputPosition - distance))
        let destination = UnsafeMutableRawPointer(output.advanced(by: outputPosition))
        destination.storeBytes(of: source.loadUnaligned(as: block), as: block)
        return
    }
    copyLZMatch(
        window: window, windowMask: windowMask, windowPosition: windowPosition,
        distance: distance, output: output, outputPosition: outputPosition, count: count
    )
}

@inline(__always)
func copyLZMatch(
    window: UnsafePointer<UInt8>, windowMask: Int, windowPosition: Int,
    distance: Int, output: UnsafeMutablePointer<UInt8>, outputPosition: Int, count: Int
) {
    let windowCount = windowMask &+ 1
    let destination = output.advanced(by: outputPosition)

    if distance == 1 {
        let previous = outputPosition > 0 ? output[outputPosition &- 1] : window[(windowPosition &- 1) & windowMask]
        Darwin.memset(destination, Int32(previous), count)
    } else {
        let periodCount = min(distance, count)
        let behind = distance &- outputPosition
        if behind <= 0, count <= distance, count >= 2, count <= 16 {
            let from = output.advanced(by: 0 &- behind)
            copyLZSpan(from: from, to: destination, count: count)
            return
        }
        var prefix = 0
        if behind > 0 {
            prefix = min(periodCount, behind)
            let sourcePosition = (windowPosition &- behind) & windowMask
            let first = min(prefix, windowCount &- sourcePosition)
            destination.update(from: window.advanced(by: sourcePosition), count: first)
            if first < prefix {
                destination.advanced(by: first).update(from: window, count: prefix &- first)
            }
        }
        if prefix < periodCount {
            destination.advanced(by: prefix).update(
                from: output.advanced(by: prefix &- behind),
                count: periodCount &- prefix
            )
        }

        // The first `distance` bytes are old history. Once staged, every
        // further byte is the same period repeated. Doubling already-written
        // caller output keeps every individual raw copy non-overlapping.
        var copied = periodCount
        while copied < count {
            let batch = min(copied, count &- copied)
            destination.advanced(by: copied).update(from: destination, count: batch)
            copied &+= batch
        }
    }
}
