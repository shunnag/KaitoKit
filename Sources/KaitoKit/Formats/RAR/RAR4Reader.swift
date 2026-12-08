import Foundation

// Provenance:
// - RAR 1.5-4.x unofficial format notes:
//   https://github.com/bitplane/rar-research/blob/master/doc/RAR15_40_FORMAT_SPECIFICATION.md
// - libarchive's BSD-2-licensed archive_read_support_format_rar.c was consulted
//   for format behaviour (block traversal, optional-field order, Unicode-name
//   decoding, and extended timestamps), not for code or structure:
//   https://github.com/libarchive/libarchive/blob/master/libarchive/archive_read_support_format_rar.c
// - Independent-member prefetch follows KaitoKit's own RAR5Reader and
//   IndependentEntryPrefetcher; decoder storage sizes come from RAR29Decoder.
//   Prefetch decoders reject PPMd at that decoder's model allocation boundary.
// No 7-Zip Rar29, unrar source, XADMaster, or The Unarchiver source was used.

/// Reader for the RAR 1.5-4.x container (normally called "RAR4").
///
/// Implements RAR 1.3/1.5 (unpack version 15) adaptive Huffman and LZ,
/// RAR 2.0/2.5 (versions 20/26) LZ and audio streams, plus RAR 2.9/3.x
/// (version 29) LZ/PPMd-H streams, native standard filters, solid groups, SFX,
/// old/new multi-volume sets, and data/header encryption. Custom RAR VM
/// programs fail explicitly.
final class RAR4Reader: FormatReader {
    static let signature: [UInt8] = [
        0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00,
    ]

    let additionalVolumeBytes: UInt64
    let format: ArchiveFormat = .rar
    private(set) var entries: [ArchiveEntry]
    private(set) var nameCodec: ArchiveNameEncoding?

    private let source: any ByteSource
    private let sourceURL: URL?
    private let options: ReaderOptions
    private let openedWithCredentials: Bool
    private lazy var allowsSolidHistory = !openedWithCredentials && !entries.contains(where: \.isEncrypted)
    private let records: [RAR4EntryRecord]
    private let solidGroupMembers: [Int: [Int]]
    private let firstEncryptedSolidMembers: [Int: Int]
    private let keyCache: RAR3KeyCache
    private var password: String?
    private var solidCoordinators: [Int: RARSolidCoordinator<RAR29Decoder.SolidState>] = [:]
    private var solid20Coordinators: [Int: RARSolidCoordinator<RAR20Decoder.SolidState>] = [:]
    private var solid15Coordinators: [Int: RARSolidCoordinator<RAR15Decoder.SolidState>] = [:]
    private var activeSolidGroup: Int?
    /// Which RAR3 password encoding the writer used, once a CRC has decided it.
    final class PasswordEncodingSelection {
        var unixScalars: Bool?
    }
    private let passwordEncodings: PasswordEncodingSelection
    private var isPasswordProbe = false
    // Decodes later independent members on the shared leaf pool.
    private var prefetcherInitialized = false
    private lazy var prefetcher: IndependentEntryPrefetcher? = {
        prefetcherInitialized = true
        return makePrefetcher()
    }()
    // Test hooks use the same plans and scheduler as the public stream path.
    var prefetcherForTesting: IndependentEntryPrefetcher? { prefetcher }
    func prefetchCandidateForTesting(_ index: Int) -> IndependentEntryPrefetcher.Candidate? {
        Self.prefetchCandidate(index, entries: entries, records: records)
    }

    var resolvedPassword: String? { password }

    deinit {
        // An in-flight job retains the scheduler, so reader teardown must
        // explicitly stop it without creating an otherwise unused scheduler.
        if prefetcherInitialized { prefetcher?.abandon() }
    }

    init(
        source: any ByteSource,
        options: ReaderOptions,
        sourceURL: URL? = nil,
        sourceDirectoryAnchor: FileByteSource.DirectoryAnchor? = nil,
        signatureOffset: UInt64? = nil
    ) throws {
        self.source = source
        self.sourceURL = sourceURL
        self.options = options
        let resolvedSignatureOffset: UInt64
        if let signatureOffset {
            resolvedSignatureOffset = signatureOffset
        } else {
            guard let match = try RARSignatureScanner.find(source: source),
                  match.version == .rar4 else {
                throw KaitoError.unsupportedFormat
            }
            resolvedSignatureOffset = match.offset
        }
        let keyCache = RAR3KeyCache()
        let passwordEncodings = PasswordEncodingSelection()
        self.keyCache = keyCache
        self.passwordEncodings = passwordEncodings
        let parsed = try RAR4EntryPublisher.parse(
            source: source,
            sourceURL: sourceURL,
            sourceDirectoryAnchor: sourceDirectoryAnchor,
            options: options,
            signatureOffset: resolvedSignatureOffset,
            headerKeyCache: keyCache,
            passwordEncodings: passwordEncodings
        )
        self.additionalVolumeBytes = parsed.additionalVolumeBytes
        self.entries = parsed.entries
        self.records = parsed.records
        let groups = Self.indexSolidGroups(parsed.entries)
        self.solidGroupMembers = groups
        self.firstEncryptedSolidMembers = Self.indexPasswordProbes(groups, records: parsed.records)
        self.nameCodec = parsed.nameCodec
        self.openedWithCredentials = parsed.resolvedPassword != nil
        self.password = parsed.resolvedPassword
    }

    private init(
        source: any ByteSource,
        sourceURL: URL?,
        options: ReaderOptions,
        additionalVolumeBytes: UInt64,
        openedWithCredentials: Bool,
        entries: [ArchiveEntry],
        records: [RAR4EntryRecord],
        nameCodec: ArchiveNameEncoding?,
        keyCache: RAR3KeyCache = RAR3KeyCache(),
        unixScalars: Bool? = nil
    ) {
        self.keyCache = keyCache
        self.passwordEncodings = PasswordEncodingSelection()
        self.passwordEncodings.unixScalars = unixScalars
        self.source = source
        self.sourceURL = sourceURL
        self.options = options
        self.openedWithCredentials = openedWithCredentials
        self.additionalVolumeBytes = additionalVolumeBytes
        self.entries = entries
        self.records = records
        let groups = Self.indexSolidGroups(entries)
        self.solidGroupMembers = groups
        self.firstEncryptedSolidMembers = Self.indexPasswordProbes(groups, records: records)
        self.nameCodec = nameCodec
        self.password = options.password
    }

    func reopened(options: ReaderOptions) -> sending (any FormatReader)? {
        RAR4Reader(
            source: source,
            sourceURL: sourceURL,
            options: options,
            additionalVolumeBytes: additionalVolumeBytes,
            openedWithCredentials: openedWithCredentials,
            entries: entries,
            records: records,
            nameCodec: nameCodec,
            unixScalars: options.password == password ? passwordEncodings.unixScalars : nil
        )
    }

    func setPassword(_ password: String?) {
        guard self.password != password else { return }
        self.password = password
        keyCache.removeAll()
        passwordEncodings.unixScalars = nil
        for coordinator in solidCoordinators.values {
            coordinator.invalidateAndRelease()
        }
        for coordinator in solid20Coordinators.values {
            coordinator.invalidateAndRelease()
        }
        for coordinator in solid15Coordinators.values {
            coordinator.invalidateAndRelease()
        }
        solidCoordinators.removeAll(keepingCapacity: false)
        solid20Coordinators.removeAll(keepingCapacity: false)
        solid15Coordinators.removeAll(keepingCapacity: false)
        activeSolidGroup = nil
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        guard entry.index >= 0,
              entry.index < records.count,
              entries[entry.index] == entry else {
            throw KaitoError.notFound("RAR4 entry index \(entry.index)")
        }

        let record = records[entry.index]
        guard !record.isSplit else {
            if sourceURL == nil {
                throw KaitoError.unsupportedMethod("multi-volume from Data")
            }
            throw KaitoError.truncated
        }
        guard record.unpackVersion >= 15 else {
            throw KaitoError.unsupportedMethod(
                "RAR4 unpack version \(record.unpackVersion)"
            )
        }
        if !isPasswordProbe, passwordEncodings.unixScalars == nil, let password,
           password.unicodeScalars.contains(where: { $0.value > 0xffff }) {
            // The encoding is a writer property. Resolve it once, at the first
            // nonempty encrypted member of the solid prefix, even for random
            // access. An empty member's CRC cannot distinguish the candidates.
            let probeIndex = entry.solidGroup >= 0
                ? firstEncryptedSolidMembers[entry.solidGroup]
                : (record.isEncrypted && record.unpackedSize > 0 ? entry.index : nil)
            if let probeIndex, probeIndex <= entry.index {
                try resolvePasswordEncoding(for: probeIndex, limits: limits)
            }
        }
        if entry.solidGroup >= 0 {
            return try streamSolidEntry(
                entry,
                group: entry.solidGroup,
                limits: limits
            )
        }
        let payload = try Self.preparePayload(
            record,
            entryIndex: entry.index,
            limits: limits,
            password: password,
            keyCache: keyCache,
            unixScalars: passwordEncodings.unixScalars ?? false
        )

        let decompressor: any Decompressor
        switch record.method {
        case RAR4Method.stored:
            guard record.isEncrypted || record.packedSize == record.unpackedSize else {
                throw KaitoError.malformed(
                    "RAR4 stored entry has unequal packed and unpacked sizes"
                )
            }
            guard !record.isEncrypted || record.unpackedSize <= record.packedSize else {
                throw KaitoError.malformed(
                    "RAR4 encrypted stored entry exceeds its ciphertext"
                )
            }
            decompressor = try CopyDecompressor(
                source: payload.source,
                offset: payload.offset,
                compressedSize: record.unpackedSize
            )
        case RAR4Method.compressed:
            if let prefetched = try prefetcher?.take(entry.index) {
                // The batch checked the CRC before publication. The ordinary
                // stream below still verifies it like the serial path.
                decompressor = try CopyDecompressor(
                    source: prefetched,
                    offset: 0,
                    compressedSize: prefetched.length
                )
            } else {
                decompressor = try Self.makeCompressedDecompressor(
                    source: payload.source,
                    offset: payload.offset,
                    compressedSize: record.packedSize,
                    uncompressedSize: record.unpackedSize,
                    unpackVersion: record.unpackVersion,
                    method: record.method,
                    dictionarySize: record.dictionarySize,
                    isSolid: record.firstFlags & RAR4FileFlag.solid != 0,
                    limits: limits,
                    mismatchIsWrongPassword: record.isEncrypted
                )
            }
        default:
            throw KaitoError.unsupportedMethod(
                String(format: "RAR4 method 0x%02x", record.method)
            )
        }

        prefetcher?.schedule(after: entry.index)

        return try EntryStream(
            decompressor: decompressor,
            length: record.unpackedSize,
            expectedCRC32: record.crc32,
            entryIndex: entry.index,
            limits: limits,
            checksumMismatchIsWrongPassword: record.isEncrypted
        )
    }

    private func selectSolidGroup(_ group: Int) {
        if let activeSolidGroup, activeSolidGroup != group {
            solidCoordinators[activeSolidGroup]?.invalidateAndRelease()
            solid15Coordinators[activeSolidGroup]?.invalidateAndRelease()
            solid20Coordinators[activeSolidGroup]?.invalidateAndRelease()
        }
        activeSolidGroup = group
    }

    private var solidHistoryBudget: ParallelDecodeMemoryBudget? {
        guard let budget = options.solidHistoryBudget, password == nil, allowsSolidHistory else { return nil }
        return budget
    }

    private func streamSolidEntry(
        _ entry: ArchiveEntry,
        group: Int,
        limits: ReadLimits
    ) throws -> EntryStream {
        if let indices = solidGroupMembers[group], let first = indices.first {
            if records[first].unpackVersion == 15 {
                return try streamSolid15Entry(entry, group: group, limits: limits)
            }
            if records[first].unpackVersion == 20 || records[first].unpackVersion == 26 {
                return try streamSolid20Entry(entry, group: group, limits: limits)
            }
        }
        selectSolidGroup(group)

        let coordinator: RARSolidCoordinator<RAR29Decoder.SolidState>
        if let existing = solidCoordinators[group] {
            coordinator = existing
        } else {
            guard let groupIndices = solidGroupMembers[group],
                  !groupIndices.isEmpty,
                  groupIndices.first == group,
                  groupIndices.contains(entry.index) else {
                throw KaitoError.malformed(
                    "RAR4 solid group membership is inconsistent"
                )
            }

            let dictionarySize = records[groupIndices[0]].dictionarySize
            for index in groupIndices {
                let member = records[index]
                guard RAR4Method.compressed.contains(member.method) else {
                    throw KaitoError.unsupportedMethod(
                        "RAR4 solid group containing a stored entry"
                    )
                }
                guard member.unpackVersion == 29 else {
                    throw KaitoError.unsupportedMethod(
                        "RAR4 solid unpack version \(member.unpackVersion)"
                    )
                }
                guard member.dictionarySize == dictionarySize else {
                    throw KaitoError.malformed(
                        "RAR4 solid dictionary size changes within a group"
                    )
                }
                guard !member.isSplit else {
                    if sourceURL == nil {
                        throw KaitoError.unsupportedMethod(
                            "multi-volume from Data"
                        )
                    }
                    throw KaitoError.truncated
                }
            }

            let capturedEntries = entries
            let capturedRecords = records
            let capturedPassword = password
            let capturedKeyCache = keyCache
            // Later sequential reads may verify additional members after this
            // coordinator is created. Share the selection box, not a snapshot.
            let capturedEncodings = passwordEncodings
            coordinator = RARSolidCoordinator<RAR29Decoder.SolidState>(
                formatLabel: "RAR4",
                entryIndices: groupIndices,
                dictionarySize: dictionarySize,
                limits: limits,
                historyBudget: solidHistoryBudget, publishedEntries: capturedEntries
            ) { index, state in
                guard capturedEntries.indices.contains(index),
                      capturedRecords.indices.contains(index) else {
                    throw KaitoError.malformed(
                        "RAR4 solid coordinator references an invalid entry"
                    )
                }
                return try Self.makeSolidVerifiedStream(
                    entry: capturedEntries[index],
                    record: capturedRecords[index],
                    limits: limits,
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

    private func streamSolid15Entry(
        _ entry: ArchiveEntry,
        group: Int,
        limits: ReadLimits
    ) throws -> EntryStream {
        selectSolidGroup(group)

        let coordinator: RARSolidCoordinator<RAR15Decoder.SolidState>
        if let existing = solid15Coordinators[group] {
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
                guard member.unpackVersion == 15 else {
                    throw KaitoError.unsupportedMethod("RAR4 solid unpack version \(member.unpackVersion)")
                }
                guard member.dictionarySize == dictionarySize else {
                    throw KaitoError.malformed("RAR4 solid dictionary size changes within a group")
                }
                guard !member.isSplit else {
                    if sourceURL == nil { throw KaitoError.unsupportedMethod("multi-volume from Data") }
                    throw KaitoError.truncated
                }
            }
            let capturedEntries = entries
            let capturedRecords = records
            let capturedPassword = password
            let capturedKeyCache = keyCache
            let capturedEncodings = passwordEncodings
            coordinator = RARSolidCoordinator<RAR15Decoder.SolidState>(
                formatLabel: "RAR4",
                entryIndices: groupIndices,
                dictionarySize: dictionarySize,
                limits: limits,
                historyBudget: solidHistoryBudget, publishedEntries: capturedEntries
            ) { index, state in
                guard capturedEntries.indices.contains(index), capturedRecords.indices.contains(index) else {
                    throw KaitoError.malformed("RAR4 solid coordinator references an invalid entry")
                }
                return try Self.makeSolidVerifiedStream15(
                    entry: capturedEntries[index], record: capturedRecords[index], limits: limits, state: state,
                    password: capturedPassword, keyCache: capturedKeyCache,
                    unixScalars: capturedEncodings.unixScalars ?? false
                )
            }
            solid15Coordinators[group] = coordinator
        }

        let range = try coordinator.stream(entryIndex: entry.index, unpackedSize: records[entry.index].unpackedSize)
        return try EntryStream(
            decompressor: range, length: records[entry.index].unpackedSize,
            expectedCRC32: nil, entryIndex: entry.index, limits: limits
        )
    }

    private func streamSolid20Entry(
        _ entry: ArchiveEntry,
        group: Int,
        limits: ReadLimits
    ) throws -> EntryStream {
        selectSolidGroup(group)

        let coordinator: RARSolidCoordinator<RAR20Decoder.SolidState>
        if let existing = solid20Coordinators[group] {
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
                guard member.unpackVersion == 20 || member.unpackVersion == 26 else {
                    throw KaitoError.unsupportedMethod("RAR4 solid unpack version \(member.unpackVersion)")
                }
                guard !member.isSplit else {
                    if sourceURL == nil { throw KaitoError.unsupportedMethod("multi-volume from Data") }
                    throw KaitoError.truncated
                }
            }
            let capturedEntries = entries
            let capturedRecords = records
            let capturedPassword = password
            let capturedKeyCache = keyCache
            let capturedEncodings = passwordEncodings
            coordinator = RARSolidCoordinator<RAR20Decoder.SolidState>(
                formatLabel: "RAR4",
                entryIndices: groupIndices,
                dictionarySize: dictionarySize,
                limits: limits,
                historyBudget: solidHistoryBudget, publishedEntries: capturedEntries
            ) { index, state in
                guard capturedEntries.indices.contains(index), capturedRecords.indices.contains(index) else {
                    throw KaitoError.malformed("RAR4 solid coordinator references an invalid entry")
                }
                return try Self.makeSolidVerifiedStream20(
                    entry: capturedEntries[index], record: capturedRecords[index], limits: limits, state: state,
                    password: capturedPassword, keyCache: capturedKeyCache,
                    unixScalars: capturedEncodings.unixScalars ?? false
                )
            }
            solid20Coordinators[group] = coordinator
        }
        let range = try coordinator.stream(entryIndex: entry.index, unpackedSize: records[entry.index].unpackedSize)
        return try EntryStream(
            decompressor: range, length: records[entry.index].unpackedSize,
            expectedCRC32: nil, entryIndex: entry.index, limits: limits
        )
    }

    private static func makeSolidVerifiedStream15(
        entry: ArchiveEntry,
        record: RAR4EntryRecord,
        limits: ReadLimits,
        state: RAR15Decoder.SolidState,
        password: String?,
        keyCache: RAR3KeyCache,
        unixScalars: Bool
    ) throws -> EntryStream {
        guard RAR4Method.compressed.contains(record.method), record.unpackVersion == 15 else {
            throw KaitoError.unsupportedMethod("RAR4 unsupported solid stream member")
        }
        let payload = try preparePayload(
            record, entryIndex: entry.index, limits: limits,
            password: password, keyCache: keyCache, unixScalars: unixScalars
        )
        do {
            let decoder = try RAR15Decoder(
                source: payload.source, offset: payload.offset,
                compressedSize: record.packedSize, expectedSize: record.unpackedSize,
                unpackVersion: record.unpackVersion, method: record.method,
                dictionarySize: record.dictionarySize,
                isSolid: record.firstFlags & RAR4FileFlag.solid != 0,
                limits: limits, solidState: state
            )
            let protected: any Decompressor = record.isEncrypted
                ? RARPasswordAmbiguousDecompressor(base: decoder, expectedSize: record.unpackedSize)
                : decoder
            return try EntryStream(
                decompressor: protected, length: record.unpackedSize,
                expectedCRC32: record.crc32, entryIndex: entry.index, limits: limits,
                checksumMismatchIsWrongPassword: record.isEncrypted
            )
        } catch {
            guard record.isEncrypted else { throw error }
            try RARPasswordAmbiguousDecompressor.rethrowNormalized(error)
        }
    }

    private static func makeSolidVerifiedStream20(
        entry: ArchiveEntry,
        record: RAR4EntryRecord,
        limits: ReadLimits,
        state: RAR20Decoder.SolidState,
        password: String?,
        keyCache: RAR3KeyCache,
        unixScalars: Bool
    ) throws -> EntryStream {
        guard RAR4Method.compressed.contains(record.method),
              record.unpackVersion == 20 || record.unpackVersion == 26 else {
            throw KaitoError.unsupportedMethod("RAR4 unsupported solid stream member")
        }
        let payload = try preparePayload(
            record, entryIndex: entry.index, limits: limits,
            password: password, keyCache: keyCache, unixScalars: unixScalars
        )
        do {
            let decoder = try RAR20Decoder(
                source: payload.source, offset: payload.offset,
                compressedSize: record.packedSize, expectedSize: record.unpackedSize,
                unpackVersion: record.unpackVersion, method: record.method,
                dictionarySize: record.dictionarySize,
                isSolid: record.firstFlags & RAR4FileFlag.solid != 0,
                limits: limits, solidState: state
            )
            let protected: any Decompressor = record.isEncrypted
                ? RARPasswordAmbiguousDecompressor(base: decoder, expectedSize: record.unpackedSize)
                : decoder
            return try EntryStream(
                decompressor: protected, length: record.unpackedSize,
                expectedCRC32: record.crc32, entryIndex: entry.index, limits: limits,
                checksumMismatchIsWrongPassword: record.isEncrypted
            )
        } catch {
            guard record.isEncrypted else { throw error }
            try RARPasswordAmbiguousDecompressor.rethrowNormalized(error)
        }
    }

    /// CRC verification is streamed through a small scratch buffer. Failed
    /// candidates never change the caller's solid coordinator or emit bytes.
    private func resolvePasswordEncoding(for index: Int, limits: ReadLimits) throws {
        guard passwordEncodings.unixScalars == nil else { return }
        var firstError: (any Error)?
        for unixScalars in [false, true] {
            let probe = RAR4Reader(
                source: source, sourceURL: sourceURL, options: options,
                additionalVolumeBytes: additionalVolumeBytes, openedWithCredentials: true,
                entries: entries, records: records, nameCodec: nameCodec,
                keyCache: keyCache, unixScalars: unixScalars
            )
            probe.password = password
            probe.isPasswordProbe = true
            do {
                let stream = try probe.stream(for: entries[index], limits: limits)
                var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
                while try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }) > 0 {}
                passwordEncodings.unixScalars = unixScalars
                return
            } catch {
                // Garbage plaintext can also look like an unsupported VM filter
                // or an excessive PPMd allocation. Try the other bounded candidate.
                if firstError == nil { firstError = error }
            }
        }
        throw firstError ?? KaitoError.wrongPassword
    }

    private static func indexSolidGroups(
        _ entries: [ArchiveEntry]
    ) -> [Int: [Int]] {
        var result: [Int: [Int]] = [:]
        for index in entries.indices where entries[index].solidGroup >= 0 {
            result[entries[index].solidGroup, default: []].append(index)
        }
        return result
    }

    private static func indexPasswordProbes(
        _ groups: [Int: [Int]], records: [RAR4EntryRecord]
    ) -> [Int: Int] {
        // Precompute once so an unencrypted or empty solid prefix does not
        // trigger an O(N) member search for every entry.
        groups.compactMapValues { members in
            members.first { records[$0].isEncrypted && records[$0].unpackedSize > 0 }
        }
    }

    // MARK: - Independent-member prefetch

    private func makePrefetcher() -> IndependentEntryPrefetcher? {
        let workers = options.resolvedDecodeThreads
        guard workers >= 2, !isPasswordProbe else { return nil }
        let entries = entries, records = records, limits = options.limits
        let modelConstructionObserver = RAR29Decoder.testingPPMdModelConstruction
        return IndependentEntryPrefetcher(
            workers: workers,
            memoryBudget: limits.resolvedParallelDecodeMemory(),
            memberCount: records.count,
            candidate: { index in
                Self.prefetchCandidate(index, entries: entries, records: records)
            },
            decodeBatch: { members, shouldStop in
                // Dispatch does not inherit task locals. Carry the allocation
                // observer into workers so tests cover the real batch path.
                RAR29Decoder.$testingPPMdModelConstruction.withValue(modelConstructionObserver) {
                    Self.decodeIndependentBatch(members, records: records, limits: limits, shouldStop: shouldStop)
                }
            }
        )
    }

    /// Complete, independent, unencrypted version-29 compressed files only.
    /// Stored members keep the same serial copy path as RAR5 stored members.
    private static func prefetchCandidate(
        _ index: Int,
        entries: [ArchiveEntry],
        records: [RAR4EntryRecord]
    ) -> IndependentEntryPrefetcher.Candidate? {
        guard entries.indices.contains(index), records.indices.contains(index) else { return nil }
        let entry = entries[index], record = records[index]
        let excludedFlags = RAR4FileFlag.solid | RAR4FileFlag.encrypted
            | RAR4FileFlag.splitBefore | RAR4FileFlag.splitAfter
        guard entry.solidGroup < 0, entry.kind == .file, !entry.isIncomplete,
              (record.firstFlags | record.lastFlags) & excludedFlags == 0,
              record.packedSegments.count == 1,
              record.unpackVersion == 29, RAR4Method.compressed.contains(record.method),
              record.unpackedSize > 0,
              record.unpackedSize <= UInt64(IndependentEntryPrefetcher.maximumMemberSize),
              let outputSize = Int(exactly: record.unpackedSize),
              let packedSize = Int(exactly: record.packedSize),
              let dictionarySize = Int(exactly: record.dictionarySize) else { return nil }
        let window = RAR29Decoder.retainedWindowSize(
            expectedSize: record.unpackedSize, dictionarySize: dictionarySize
        )
        // Count both lazily allocated filter buffers even for unfiltered
        // members: concurrent extractors share the parallel decode allowance.
        // PPMd arenas are excluded by the worker decoder before allocation.
        let overhead = window + RAR29Decoder.huffmanTableBytes
            + RAR29Decoder.sentinelByteCount + 2 * RARStandardFilters.rar3WorkAreaSize
        let (scratchBytes, overflow) = packedSize.addingReportingOverflow(overhead)
        guard !overflow else { return nil }
        return IndependentEntryPrefetcher.Candidate(
            index: index, outputSize: outputSize, scratchBytes: scratchBytes,
            packedSegment: record.packedSegments.first,
            headerOffset: entry.formatSpecific["headerOffset"].flatMap(UInt64.init)
        )
    }

    /// Read consecutive packed bodies together when they share a plain file.
    /// A failed member remains absent so the serial decoder reports its exact
    /// error and partial output. Jobs capture records, never the mutable reader.
    private static func decodeIndependentBatch(
        _ members: [IndependentEntryPrefetcher.Candidate],
        records: [RAR4EntryRecord],
        limits: ReadLimits,
        shouldStop: () -> Bool
    ) -> [Data?] {
        var outputs = [Data?](repeating: nil, count: members.count)
        guard !shouldStop() else { return outputs }
        let span = PrefetchedPackedSpan.read(members: members)
        for (position, member) in members.enumerated() {
            if shouldStop() { break }
            outputs[position] = try? decodeIndependentMember(
                records[member.index], entryIndex: member.index, limits: limits, span: span
            )
        }
        return outputs
    }

    /// Drain the ordinary decoder with one spare byte to check the declared
    /// end, then verify CRC32 before making any output available to the reader.
    private static func decodeIndependentMember(
        _ record: RAR4EntryRecord,
        entryIndex: Int,
        limits: ReadLimits,
        span: PrefetchedPackedSpan?
    ) throws -> Data {
        let payload = try preparePayload(
            record, entryIndex: entryIndex, limits: limits,
            password: nil, keyCache: RAR3KeyCache(), unixScalars: false
        )
        let source: any ByteSource
        if let span, span.covers(payload.offset, length: record.packedSize) {
            source = span
        } else {
            source = payload.source
        }
        let decoder = try makeCompressedDecompressor(
            source: source, offset: payload.offset, compressedSize: record.packedSize,
            uncompressedSize: record.unpackedSize, unpackVersion: record.unpackVersion,
            method: record.method, dictionarySize: record.dictionarySize,
            isSolid: false, limits: limits, mismatchIsWrongPassword: false,
            allowsPPMd: false
        )
        let size = try Checked.toInt(record.unpackedSize)
        var output = Data(count: size + 1)
        try output.withUnsafeMutableBytes { destination in
            var total = 0
            while total <= size, !decoder.isFinished {
                let count = try decoder.read(into: UnsafeMutableRawBufferPointer(
                    rebasing: destination[total..<(size + 1)]
                ))
                guard count > 0 else { break }
                total += count
            }
            guard total == size, decoder.isFinished else {
                throw KaitoError.malformed("RAR4 prefetched member size mismatch")
            }
        }
        output.removeLast()
        guard CRC32.checksum(output) == record.crc32 else {
            throw KaitoError.checksumMismatch(entry: entryIndex)
        }
        return output
    }

    private static func makeSolidVerifiedStream(
        entry: ArchiveEntry,
        record: RAR4EntryRecord,
        limits: ReadLimits,
        state: RAR29Decoder.SolidState,
        password: String?,
        keyCache: RAR3KeyCache,
        unixScalars: Bool
    ) throws -> EntryStream {
        guard RAR4Method.compressed.contains(record.method),
              record.unpackVersion == 29 else {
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
        let decompressor = try makeCompressedDecompressor(
            source: payload.source,
            offset: payload.offset,
            compressedSize: record.packedSize,
            uncompressedSize: record.unpackedSize,
            unpackVersion: record.unpackVersion,
            method: record.method,
            dictionarySize: record.dictionarySize,
            isSolid: record.firstFlags & RAR4FileFlag.solid != 0,
            limits: limits,
            solidState: state,
            mismatchIsWrongPassword: record.isEncrypted
        )
        return try EntryStream(
            decompressor: decompressor,
            length: record.unpackedSize,
            expectedCRC32: record.crc32,
            entryIndex: entry.index,
            limits: limits,
            checksumMismatchIsWrongPassword: record.isEncrypted
        )
    }

    /// Builds the bounded packed view shared by independent and solid decoders.
    /// The declared packed size is limit-checked and every split part's CRC is
    /// verified and retained before a decoder reads; encrypted data becomes one AES-CBC view.
    private static func preparePayload(
        _ record: RAR4EntryRecord,
        entryIndex: Int,
        limits: ReadLimits,
        password: String?,
        keyCache: RAR3KeyCache,
        unixScalars: Bool
    ) throws -> (source: any ByteSource, offset: UInt64) {
        try Checked.size(record.packedSize, limit: limits.maxEntrySize)
        let segments = try validatePackedParts(record, entryIndex: entryIndex, limits: limits)

        let packed: (source: any ByteSource, offset: UInt64)
        if segments.count == 1,
           let segment = segments.first {
            packed = (segment.source, segment.offset)
        } else if record.packedSize == 0 {
            packed = (DataByteSource(data: Data()), 0)
        } else {
            packed = (
                try ConcatenatedByteSource(
                    segments: segments,
                    maximumLength: record.packedSize,
                    maximumSegmentCount: limits.maxVolumeCount,
                    label: "RAR split stream"
                ),
                0
            )
        }

        guard record.isEncrypted else { return packed }
        guard let password else { throw KaitoError.passwordRequired }
        guard let salt = record.salt else {
            throw KaitoError.unsupportedMethod(
                "RAR4 encrypted file data without a RAR3 salt"
            )
        }
        let derived = try keyCache.key(
            password: password, salt: salt,
            unixScalars: unixScalars
        )
        let decrypted = try RARAESCBCByteSource(
            source: packed.source,
            ciphertextOffset: packed.offset,
            ciphertextSize: record.packedSize,
            // RAR does not retain the pre-padding packed byte count. The
            // compression end marker (or a stored member's declared size)
            // keeps consumers from observing decrypted AES padding.
            plaintextSize: record.packedSize,
            key: derived.key,
            initializationVector: derived.initializationVector
        )
        return (decrypted, 0)
    }

    private static func makeCompressedDecompressor(
        source: any ByteSource,
        offset: UInt64,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        unpackVersion: UInt8,
        method: UInt8,
        dictionarySize: UInt64,
        isSolid: Bool,
        limits: ReadLimits,
        solidState: RAR29Decoder.SolidState? = nil,
        mismatchIsWrongPassword: Bool,
        allowsPPMd: Bool = true
    ) throws -> any Decompressor {
        do {
            let decoder: any Decompressor
            if unpackVersion == 15 {
                guard solidState == nil else {
                    throw KaitoError.unsupportedMethod("RAR4 solid unpack version \(unpackVersion)")
                }
                decoder = try RAR15Decoder(
                    source: source,
                    offset: offset,
                    compressedSize: compressedSize,
                    expectedSize: uncompressedSize,
                    unpackVersion: unpackVersion,
                    method: method,
                    dictionarySize: dictionarySize,
                    isSolid: isSolid,
                    limits: limits
                )
            } else if unpackVersion == 20 || unpackVersion == 26 {
                guard solidState == nil else {
                    throw KaitoError.unsupportedMethod("RAR4 solid unpack version \(unpackVersion)")
                }
                decoder = try RAR20Decoder(
                    source: source,
                    offset: offset,
                    compressedSize: compressedSize,
                    expectedSize: uncompressedSize,
                    unpackVersion: unpackVersion,
                    method: method,
                    dictionarySize: dictionarySize,
                    isSolid: isSolid,
                    limits: limits
                )
            } else {
                decoder = try RAR29Decoder(
                    source: source,
                    offset: offset,
                    compressedSize: compressedSize,
                    expectedSize: uncompressedSize,
                    unpackVersion: unpackVersion,
                    method: method,
                    dictionarySize: dictionarySize,
                    isSolid: isSolid,
                    limits: limits,
                    solidState: solidState,
                    allowsPPMd: allowsPPMd
                )
            }
            guard mismatchIsWrongPassword else { return decoder }
            return RARPasswordAmbiguousDecompressor(
                base: decoder,
                expectedSize: uncompressedSize
            )
        } catch {
            guard mismatchIsWrongPassword else { throw error }
            try RARPasswordAmbiguousDecompressor.rethrowNormalized(error)
        }
    }

    private static func validatePackedParts(
        _ record: RAR4EntryRecord,
        entryIndex: Int,
        limits: ReadLimits
    ) throws -> [SourceSegment] {
        guard record.packedPartCRC32.count == record.packedSegments.count else {
            throw KaitoError.malformed("RAR4 split integrity metadata is inconsistent")
        }
        let checked = record.packedPartCRC32.map { $0 != nil }
        guard checked.contains(true) else { return record.packedSegments }
        return try RARVerifiedPackedParts.prepare(
            segments: record.packedSegments, checked: checked, limits: limits
        ) { index in
            guard let expected = record.packedPartCRC32[index] else { return nil }
            return RARVerifiedPackedParts.Check(crc32: expected, entryIndex: entryIndex)
        }
    }

}
