import Foundation

// Provenance:
// - Assembled from KaitoKit's own RAR4Reader, which held one copy of this path
//   for each unpack version. Format references are listed there.
// No 7-Zip Rar29, unrar source, XADMaster, or The Unarchiver source was used.

/// A decoder that can continue a RAR4 solid group from its own kind of state.
protocol RAR4SolidDecoder: Decompressor {
    associatedtype SolidState: RARSolidState

    init(
        source: any ByteSource,
        offset: UInt64,
        compressedSize: UInt64,
        expectedSize: UInt64,
        unpackVersion: UInt8,
        method: UInt8,
        dictionarySize: UInt64,
        isSolid: Bool,
        limits: ReadLimits,
        solidState: SolidState?
    ) throws
}

extension RAR15Decoder: RAR4SolidDecoder {}
extension RAR20Decoder: RAR4SolidDecoder {}
extension RAR29Decoder: RAR4SolidDecoder {
    /// Solid members are never decoded speculatively, so PPMd is always allowed.
    convenience init(
        source: any ByteSource,
        offset: UInt64,
        compressedSize: UInt64,
        expectedSize: UInt64,
        unpackVersion: UInt8,
        method: UInt8,
        dictionarySize: UInt64,
        isSolid: Bool,
        limits: ReadLimits,
        solidState: SolidState?
    ) throws {
        try self.init(
            source: source, offset: offset, compressedSize: compressedSize,
            expectedSize: expectedSize, unpackVersion: unpackVersion, method: method,
            dictionarySize: dictionarySize, isSolid: isSolid, limits: limits,
            solidState: solidState, allowsPPMd: true
        )
    }
}

/// The coordinator of one solid group without its decoder state's type.
protocol RAR4SolidGroupCoordinator: AnyObject {
    func invalidateAndRelease()
    func stream(entryIndex: Int, unpackedSize: UInt64?) throws -> any Decompressor
}

extension RARSolidCoordinator: RAR4SolidGroupCoordinator {}

extension RAR4Reader {
    /// Streams one member of a solid group through the group's coordinator.
    ///
    /// `unpackVersions` are the versions `D` shares a state between. Every member
    /// is checked in archive order before a coordinator exists: method, unpack
    /// version, dictionary, completeness. `requiresOneDictionarySize` is false for
    /// RAR 2.x, whose window has one size whatever the headers declare.
    func streamSolidEntry<D: RAR4SolidDecoder>(
        _ entry: ArchiveEntry,
        group: Int,
        limits: ReadLimits,
        decoder: D.Type,
        unpackVersions: [UInt8],
        requiresOneDictionarySize: Bool
    ) throws -> EntryStream {
        selectSolidGroup(group)

        let coordinator: any RAR4SolidGroupCoordinator
        if let existing = solidCoordinators[group] {
            coordinator = existing
        } else {
            guard let groupIndices = solidGroupMembers[group],
                  !groupIndices.isEmpty,
                  groupIndices.first == group,
                  groupIndices.contains(entry.index) else {
                throw KaitoError.malformed("RAR4 solid group membership is inconsistent")
            }

            let dictionarySize = records[groupIndices[0]].dictionarySize
            for index in groupIndices {
                let member = records[index]
                guard RAR4Method.compressed.contains(member.method) else {
                    throw KaitoError.unsupportedMethod("RAR4 solid group containing a stored entry")
                }
                guard unpackVersions.contains(member.unpackVersion) else {
                    throw KaitoError.unsupportedMethod("RAR4 solid unpack version \(member.unpackVersion)")
                }
                guard !requiresOneDictionarySize || member.dictionarySize == dictionarySize else {
                    throw KaitoError.malformed("RAR4 solid dictionary size changes within a group")
                }
                guard !member.isSplit else {
                    if sourceURL == nil {
                        throw KaitoError.unsupportedMethod("multi-volume from Data")
                    }
                    throw KaitoError.truncated
                }
            }

            let capturedEntries = entries
            let capturedRecords = records
            let capturedPassword = resolvedPassword
            let capturedKeyCache = keyCache
            // Later sequential reads may verify additional members after this
            // coordinator is created. Share the selection box, not a snapshot.
            let capturedEncodings = passwordEncodings
            coordinator = RARSolidCoordinator<D.SolidState>(
                formatLabel: "RAR4",
                entryIndices: groupIndices,
                dictionarySize: dictionarySize,
                limits: limits,
                historyBudget: solidHistoryBudget, publishedEntries: capturedEntries
            ) { index, state in
                guard capturedEntries.indices.contains(index),
                      capturedRecords.indices.contains(index) else {
                    throw KaitoError.malformed("RAR4 solid coordinator references an invalid entry")
                }
                return try Self.makeSolidVerifiedStream(
                    entry: capturedEntries[index],
                    record: capturedRecords[index],
                    limits: limits,
                    decoder: decoder,
                    unpackVersions: unpackVersions,
                    state: state,
                    password: capturedPassword,
                    keyCache: capturedKeyCache,
                    unixScalars: capturedEncodings.unixScalars ?? false
                )
            }
            solidCoordinators[group] = coordinator
        }

        let range = try coordinator.stream(
            entryIndex: entry.index,
            unpackedSize: records[entry.index].unpackedSize
        )
        // The retained inner stream verifies every skipped member and the
        // requested member.  The outer stream only enforces caller-facing size
        // semantics, avoiding a duplicate CRC pass.
        return try EntryStream(
            decompressor: range,
            length: records[entry.index].unpackedSize,
            expectedCRC32: nil,
            entryIndex: entry.index,
            limits: limits
        )
    }

    /// The CRC-checked stream of one member, continuing `state`.
    private static func makeSolidVerifiedStream<D: RAR4SolidDecoder>(
        entry: ArchiveEntry,
        record: RAR4EntryRecord,
        limits: ReadLimits,
        decoder: D.Type,
        unpackVersions: [UInt8],
        state: D.SolidState,
        password: String?,
        keyCache: RAR3KeyCache,
        unixScalars: Bool
    ) throws -> EntryStream {
        guard RAR4Method.compressed.contains(record.method),
              unpackVersions.contains(record.unpackVersion) else {
            throw KaitoError.unsupportedMethod("RAR4 unsupported solid stream member")
        }
        let payload = try preparePayload(
            record,
            entryIndex: entry.index,
            limits: limits,
            password: password,
            keyCache: keyCache,
            unixScalars: unixScalars
        )
        let decompressor = try passwordAmbiguous(record.isEncrypted, expectedSize: record.unpackedSize) {
            try D(
                source: payload.source,
                offset: payload.offset,
                compressedSize: record.packedSize,
                expectedSize: record.unpackedSize,
                unpackVersion: record.unpackVersion,
                method: record.method,
                dictionarySize: record.dictionarySize,
                isSolid: record.firstFlags & RAR4FileFlag.solid != 0,
                limits: limits,
                solidState: state
            )
        }
        return try EntryStream(
            decompressor: decompressor,
            length: record.unpackedSize,
            expectedCRC32: record.crc32,
            entryIndex: entry.index,
            limits: limits,
            checksumMismatchIsWrongPassword: record.isEncrypted
        )
    }
}
