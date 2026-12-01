import Foundation

/// SquashFS 4.0（`.squashfs` / `.sfs`、`hsqs` little-endian）の reader。
///
/// KaitoKit 既存の codec（zlib / LZMA / LZO1X / XZ / LZ4 / Zstandard）をそのまま共用し、
/// 外部ライブラリなしで全 6 種の SquashFS 4.0 圧縮方式（および非圧縮・fragment・sparse hole）を復号する。
final class SquashFSReader: FormatReader {
    static let magic: [UInt8] = [0x68, 0x73, 0x71, 0x73] // "hsqs"
    private static let superblockSize: UInt64 = 96
    private static let metadataBlockUnpackedMax = 8_192
    private static let invalidTableOffset: UInt64 = 0xFFFF_FFFF_FFFF_FFFF
    private static let noFragment: UInt32 = 0xFFFF_FFFF

    enum Compression: UInt16, Sendable {
        case gzip = 1
        case lzma = 2
        case lzo = 3
        case xz = 4
        case lz4 = 5
        case zstd = 6

        var displayName: String {
            switch self {
            case .gzip: "zlib"
            case .lzma: "LZMA"
            case .lzo: "LZO"
            case .xz: "XZ"
            case .lz4: "LZ4"
            case .zstd: "Zstandard"
            }
        }
    }

    private struct Superblock: Sendable {
        let inodeCount: UInt32
        let modificationTime: UInt32
        let blockSize: UInt32
        let fragmentEntryCount: UInt32
        let compression: Compression
        let flags: UInt16
        let idCount: UInt16
        let rootInodeRef: UInt64
        let bytesUsed: UInt64
        let idTableStart: UInt64
        let inodeTableStart: UInt64
        let directoryTableStart: UInt64
        let fragmentTableStart: UInt64
    }

    private struct FragmentEntry: Sendable {
        let start: UInt64
        let size: UInt32
    }

    private struct FileRecord: Sendable {
        let blocksStart: UInt64
        let blockSizes: [UInt32]
        let fileSize: UInt64
        let fragmentIndex: UInt32
        let fragmentOffset: UInt32
    }

    private struct SharedIndex: Sendable {
        let superblock: Superblock
        let entries: [ArchiveEntry]
        let files: [FileRecord?]
        let fragments: [FragmentEntry]
        let limits: ReadLimits
    }

    let format: ArchiveFormat = .squashfs
    var entries: [ArchiveEntry] { index.entries }
    var nameEncoding: String.Encoding? { .utf8 }

    private let source: any ByteSource
    private let index: SharedIndex

    static func hasMagic(_ prefix: [UInt8]) -> Bool {
        prefix.count >= 4 && prefix.prefix(4).elementsEqual(magic)
    }

    init(source: any ByteSource, options: ReaderOptions) throws {
        let limits = options.limits
        guard source.length >= Self.superblockSize else { throw KaitoError.truncated }
        let sbBytes = try readByteRange(source: source, offset: 0, count: Int(Self.superblockSize))
        guard Self.hasMagic(sbBytes) else { throw KaitoError.unsupportedFormat }

        let inodeCount = LittleEndian.uint32(sbBytes, at: 4)
        let modTime = LittleEndian.uint32(sbBytes, at: 8)
        let blockSize = LittleEndian.uint32(sbBytes, at: 12)
        let fragmentCount = LittleEndian.uint32(sbBytes, at: 16)
        let compressionID = LittleEndian.uint16(sbBytes, at: 20)
        let blockLog = LittleEndian.uint16(sbBytes, at: 22)
        let flags = LittleEndian.uint16(sbBytes, at: 24)
        let idCount = LittleEndian.uint16(sbBytes, at: 26)
        let versionMajor = LittleEndian.uint16(sbBytes, at: 28)
        let versionMinor = LittleEndian.uint16(sbBytes, at: 30)
        let rootInodeRef = LittleEndian.uint64(sbBytes, at: 32)
        let bytesUsed = LittleEndian.uint64(sbBytes, at: 40)
        let idTableStart = LittleEndian.uint64(sbBytes, at: 48)
        let inodeTableStart = LittleEndian.uint64(sbBytes, at: 64)
        let directoryTableStart = LittleEndian.uint64(sbBytes, at: 72)
        let fragmentTableStart = LittleEndian.uint64(sbBytes, at: 80)

        guard versionMajor == 4, versionMinor == 0 else {
            throw KaitoError.unsupportedMethod("SquashFS \(versionMajor).\(versionMinor)")
        }
        guard blockSize >= 4_096, blockSize <= 1_048_576,
              blockLog >= 12, blockLog <= 20,
              (UInt32(1) << blockLog) == blockSize else {
            throw KaitoError.malformed("SquashFS block size is invalid")
        }
        guard let compression = Compression(rawValue: compressionID) else {
            throw KaitoError.unsupportedMethod("SquashFS compression \(compressionID)")
        }
        guard bytesUsed >= Self.superblockSize, bytesUsed <= source.length else {
            throw KaitoError.truncated
        }
        guard inodeTableStart >= Self.superblockSize, inodeTableStart < bytesUsed,
              directoryTableStart >= Self.superblockSize, directoryTableStart <= bytesUsed else {
            throw KaitoError.malformed("SquashFS table offsets are invalid")
        }

        let superblock = Superblock(
            inodeCount: inodeCount,
            modificationTime: modTime,
            blockSize: blockSize,
            fragmentEntryCount: fragmentCount,
            compression: compression,
            flags: flags,
            idCount: idCount,
            rootInodeRef: rootInodeRef,
            bytesUsed: bytesUsed,
            idTableStart: idTableStart,
            inodeTableStart: inodeTableStart,
            directoryTableStart: directoryTableStart,
            fragmentTableStart: fragmentTableStart
        )

        let meta = MetadataCache(source: source, superblock: superblock, limits: limits)
        let idTable = try Self.loadIDTable(source: source, superblock: superblock, meta: meta, limits: limits)
        let fragments = try Self.loadFragmentTable(source: source, superblock: superblock, meta: meta, limits: limits)

        let methodLabel = "SquashFS (\(compression.displayName))"
        var entries: [ArchiveEntry] = []
        var files: [FileRecord?] = []
        var visitedInodes: Set<UInt64> = []
        var metadataBytes: UInt64 = 0
        var totalUncompressed: UInt64 = 0
        var stepCounter = 0

        func readDirectoryInode(ref: UInt64) throws -> (blockIndex: UInt32, blockOffset: UInt16, fileSize: UInt32, mode: UInt16, mtime: UInt32, uid: UInt32?, gid: UInt32?) {
            let parsed = try Self.readInode(ref: ref, superblock: superblock, meta: meta, idTable: idTable, limits: limits)
            guard case let .directory(blockIndex, blockOffset, fileSize) = parsed.body else {
                throw KaitoError.malformed("SquashFS expected directory inode")
            }
            return (blockIndex, blockOffset, fileSize, parsed.mode, parsed.mtime, parsed.uid, parsed.gid)
        }

        func walkDirectory(blockIndex: UInt32, blockOffset: UInt16, fileSize: UInt32, parentComponents: [String]) throws {
            guard parentComponents.count < limits.maxPathComponentCount else {
                throw KaitoError.limitExceeded("SquashFS path component count")
            }
            // SquashFS directory fileSize includes 3 bytes for implicit '.' and '..'
            guard fileSize >= 3 else { return }
            let totalDirBytes = Int(fileSize - 3)
            var dirCursor = MetadataCursor(
                tableStart: superblock.directoryTableStart,
                blockOffset: UInt64(blockIndex),
                innerOffset: Int(blockOffset)
            )
            var consumed = 0
            while consumed < totalDirBytes {
                try checkCancellation(every: stepCounter)
                stepCounter += 1
                guard totalDirBytes - consumed >= 12 else {
                    throw KaitoError.malformed("SquashFS directory header is truncated")
                }
                let headerBytes = try meta.readBytes(from: &dirCursor, count: 12)
                consumed += 12
                let countMinusOne = LittleEndian.uint32(headerBytes, at: 0)
                let startBlock = LittleEndian.uint32(headerBytes, at: 4)
                guard countMinusOne < 256 else {
                    throw KaitoError.malformed("SquashFS directory header count exceeds 256")
                }
                let entryCount = Int(countMinusOne) + 1

                for _ in 0..<entryCount {
                    try checkCancellation(every: stepCounter)
                    stepCounter += 1
                    guard totalDirBytes - consumed >= 8 else {
                        throw KaitoError.malformed("SquashFS directory entry header is truncated")
                    }
                    let entBytes = try meta.readBytes(from: &dirCursor, count: 8)
                    consumed += 8
                    let inodeInnerOffset = LittleEndian.uint16(entBytes, at: 0)
                    let nameSizeMinusOne = LittleEndian.uint16(entBytes, at: 6)
                    let nameSize = Int(nameSizeMinusOne) + 1
                    guard totalDirBytes - consumed >= nameSize else {
                        throw KaitoError.malformed("SquashFS directory entry name is truncated")
                    }
                    let nameBytes = try meta.readBytes(from: &dirCursor, count: nameSize)
                    consumed += nameSize

                    guard !nameBytes.contains(0), !nameBytes.contains(0x2F) else {
                        throw KaitoError.malformed("SquashFS entry name contains invalid character")
                    }
                    let resolvedName = EncodingDetector.resolveUndeclaredName(
                        bytes: nameBytes,
                        policy: options.encodingPolicy,
                        archiveEncoding: .utf8
                    ).string
                    guard !resolvedName.isEmpty, resolvedName != ".", resolvedName != ".." else {
                        throw KaitoError.malformed("SquashFS entry name is invalid")
                    }

                    guard entries.count < limits.maxEntryCount else {
                        throw KaitoError.limitExceeded("archive entry count")
                    }

                    let inodeRef = (UInt64(startBlock) << 16) | UInt64(inodeInnerOffset)
                    let parsed = try Self.readInode(ref: inodeRef, superblock: superblock, meta: meta, idTable: idTable, limits: limits)
                    let components = parentComponents + [resolvedName]
                    let path = components.joined(separator: "/")

                    var specific: [String: String] = ["squashfsCompression": compression.displayName]
                    if let uid = parsed.uid { specific["uid"] = String(uid) }
                    if let gid = parsed.gid { specific["gid"] = String(gid) }

                    let modDate = Date(timeIntervalSince1970: Double(parsed.mtime))
                    let perms = parsed.mode & 0o7777

                    switch parsed.body {
                    case let .directory(childBlockIndex, childBlockOffset, childFileSize):
                        guard visitedInodes.insert(inodeRef).inserted else {
                            throw KaitoError.malformed("SquashFS directory cycle detected")
                        }
                        let dirName = path + "/"
                        let rawBytes = Array(dirName.utf8)
                        metadataBytes = try Checked.add(metadataBytes, Checked.add(256, UInt64(rawBytes.count * 2)))
                        try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                        entries.append(ArchiveEntry(
                            index: entries.count,
                            rawName: RawName(bytes: rawBytes, declaredEncoding: .utf8, isDirectoryHint: true),
                            name: dirName,
                            pathComponents: components,
                            kind: .directory,
                            uncompressedSize: 0,
                            compressedSize: 0,
                            modificationDate: modDate,
                            posixPermissions: perms,
                            isEncrypted: false,
                            solidGroup: -1,
                            crc32: nil,
                            methodDescription: methodLabel,
                            formatSpecific: specific
                        ))
                        files.append(nil)
                        try walkDirectory(
                            blockIndex: childBlockIndex,
                            blockOffset: childBlockOffset,
                            fileSize: childFileSize,
                            parentComponents: components
                        )

                    case let .file(record):
                        try Checked.size(record.fileSize, limit: limits.maxEntrySize)
                        totalUncompressed = try Checked.add(totalUncompressed, record.fileSize)
                        try Checked.size(totalUncompressed, limit: limits.maxTotalUncompressedSize)
                        if record.fragmentIndex != Self.noFragment {
                            guard Int(record.fragmentIndex) < fragments.count else {
                                throw KaitoError.malformed("SquashFS fragment index out of bounds")
                            }
                        }
                        var compressedSum: UInt64 = 0
                        for word in record.blockSizes {
                            compressedSum = try Checked.add(compressedSum, UInt64(word & 0x00FF_FFFF))
                        }
                        guard try Checked.add(record.blocksStart, compressedSum) <= superblock.bytesUsed else {
                            throw KaitoError.truncated
                        }
                        let rawBytes = Array(path.utf8)
                        let blockMetaBytes = UInt64(record.blockSizes.count * 4)
                        metadataBytes = try Checked.add(metadataBytes, Checked.add(256 + blockMetaBytes, UInt64(rawBytes.count * 2)))
                        try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                        entries.append(ArchiveEntry(
                            index: entries.count,
                            rawName: RawName(bytes: rawBytes, declaredEncoding: .utf8, isDirectoryHint: false),
                            name: path,
                            pathComponents: components,
                            kind: .file,
                            uncompressedSize: record.fileSize,
                            compressedSize: record.fragmentIndex == Self.noFragment ? compressedSum : nil,
                            modificationDate: modDate,
                            posixPermissions: perms,
                            isEncrypted: false,
                            solidGroup: -1,
                            crc32: nil,
                            methodDescription: methodLabel,
                            formatSpecific: specific
                        ))
                        files.append(record)

                    case let .symlink(target):
                        try ArchivePath.validateComponentCount(
                            of: target,
                            limit: limits.maxPathComponentCount,
                            label: "SquashFS symlink target component count"
                        )
                        specific["linkPath"] = target
                        let rawBytes = Array(path.utf8)
                        metadataBytes = try Checked.add(metadataBytes, Checked.add(256, UInt64(rawBytes.count * 2 + target.utf8.count)))
                        try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                        entries.append(ArchiveEntry(
                            index: entries.count,
                            rawName: RawName(bytes: rawBytes, declaredEncoding: .utf8, isDirectoryHint: false),
                            name: path,
                            pathComponents: components,
                            kind: .symlink,
                            uncompressedSize: 0,
                            compressedSize: 0,
                            modificationDate: modDate,
                            posixPermissions: perms,
                            isEncrypted: false,
                            solidGroup: -1,
                            crc32: nil,
                            methodDescription: methodLabel,
                            formatSpecific: specific
                        ))
                        files.append(nil)

                    case .other:
                        let rawBytes = Array(path.utf8)
                        metadataBytes = try Checked.add(metadataBytes, Checked.add(256, UInt64(rawBytes.count * 2)))
                        try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                        entries.append(ArchiveEntry(
                            index: entries.count,
                            rawName: RawName(bytes: rawBytes, declaredEncoding: .utf8, isDirectoryHint: false),
                            name: path,
                            pathComponents: components,
                            kind: .other,
                            uncompressedSize: 0,
                            compressedSize: 0,
                            modificationDate: modDate,
                            posixPermissions: perms,
                            isEncrypted: false,
                            solidGroup: -1,
                            crc32: nil,
                            methodDescription: methodLabel,
                            formatSpecific: specific
                        ))
                        files.append(nil)
                    }
                }
            }
        }

        visitedInodes.insert(superblock.rootInodeRef)
        let rootDir = try readDirectoryInode(ref: superblock.rootInodeRef)
        try walkDirectory(
            blockIndex: rootDir.blockIndex,
            blockOffset: rootDir.blockOffset,
            fileSize: rootDir.fileSize,
            parentComponents: []
        )

        self.source = source
        self.index = SharedIndex(
            superblock: superblock,
            entries: entries,
            files: files,
            fragments: fragments,
            limits: limits
        )
    }

    private init(source: any ByteSource, index: SharedIndex) {
        self.source = source
        self.index = index
    }

    func reopened(options: ReaderOptions) throws -> sending (any FormatReader)? {
        SquashFSReader(source: source, index: index)
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        let idx = try recordIndex(of: entry, label: "squashfs")
        guard entry.kind == .file, let record = index.files[idx], record.fileSize > 0 else {
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        }
        let decoder = SquashFSFileDecompressor(
            source: source,
            superblock: index.superblock,
            record: record,
            fragments: index.fragments,
            limits: limits
        )
        return try EntryStream(
            decompressor: decoder,
            length: record.fileSize,
            expectedCRC32: nil,
            entryIndex: entry.index,
            limits: limits
        )
    }

    // MARK: - Inode / Table Parsing

    private struct ParsedInode {
        enum Body {
            case directory(blockIndex: UInt32, blockOffset: UInt16, fileSize: UInt32)
            case file(FileRecord)
            case symlink(String)
            case other
        }
        let mode: UInt16
        let mtime: UInt32
        let uid: UInt32?
        let gid: UInt32?
        let body: Body
    }

    private static func readInode(
        ref: UInt64,
        superblock: Superblock,
        meta: MetadataCache,
        idTable: [UInt32],
        limits: ReadLimits
    ) throws -> ParsedInode {
        let blockOffset = ref >> 16
        let innerOffset = Int(ref & 0xFFFF)
        guard innerOffset < metadataBlockUnpackedMax else {
            throw KaitoError.malformed("SquashFS inode inner offset out of bounds")
        }
        var cursor = MetadataCursor(
            tableStart: superblock.inodeTableStart,
            blockOffset: blockOffset,
            innerOffset: innerOffset
        )
        let common = try meta.readBytes(from: &cursor, count: 16)
        let inodeType = LittleEndian.uint16(common, at: 0)
        let mode = LittleEndian.uint16(common, at: 2)
        let uidIdx = Int(LittleEndian.uint16(common, at: 4))
        let gidIdx = Int(LittleEndian.uint16(common, at: 6))
        let mtime = LittleEndian.uint32(common, at: 8)
        let uid = uidIdx < idTable.count ? idTable[uidIdx] : nil
        let gid = gidIdx < idTable.count ? idTable[gidIdx] : nil

        let blockSize = UInt64(superblock.blockSize)
        switch inodeType {
        case 1: // Basic directory
            let body = try meta.readBytes(from: &cursor, count: 16)
            let dirBlock = LittleEndian.uint32(body, at: 0)
            let fileSize = UInt32(LittleEndian.uint16(body, at: 8))
            let dirOffset = LittleEndian.uint16(body, at: 10)
            return ParsedInode(mode: mode, mtime: mtime, uid: uid, gid: gid,
                               body: .directory(blockIndex: dirBlock, blockOffset: dirOffset, fileSize: fileSize))

        case 8: // Extended directory
            let body = try meta.readBytes(from: &cursor, count: 24)
            let fileSize = LittleEndian.uint32(body, at: 4)
            let dirBlock = LittleEndian.uint32(body, at: 8)
            let dirOffset = LittleEndian.uint16(body, at: 18)
            return ParsedInode(mode: mode, mtime: mtime, uid: uid, gid: gid,
                               body: .directory(blockIndex: dirBlock, blockOffset: dirOffset, fileSize: fileSize))

        case 2: // Basic regular file
            let body = try meta.readBytes(from: &cursor, count: 16)
            let blocksStart = UInt64(LittleEndian.uint32(body, at: 0))
            let fragIndex = LittleEndian.uint32(body, at: 4)
            let fragOffset = LittleEndian.uint32(body, at: 8)
            let fileSize = UInt64(LittleEndian.uint32(body, at: 12))
            let numBlocks = try Self.blockCount(fileSize: fileSize, blockSize: blockSize, hasFragment: fragIndex != noFragment, limits: limits)
            let blockSizes = try Self.readBlockSizes(count: numBlocks, cursor: &cursor, meta: meta)
            return ParsedInode(mode: mode, mtime: mtime, uid: uid, gid: gid,
                               body: .file(FileRecord(blocksStart: blocksStart, blockSizes: blockSizes,
                                                      fileSize: fileSize, fragmentIndex: fragIndex, fragmentOffset: fragOffset)))

        case 9: // Extended regular file
            let body = try meta.readBytes(from: &cursor, count: 40)
            let blocksStart = LittleEndian.uint64(body, at: 0)
            let fileSize = LittleEndian.uint64(body, at: 8)
            let fragIndex = LittleEndian.uint32(body, at: 28)
            let fragOffset = LittleEndian.uint32(body, at: 32)
            let numBlocks = try Self.blockCount(fileSize: fileSize, blockSize: blockSize, hasFragment: fragIndex != noFragment, limits: limits)
            let blockSizes = try Self.readBlockSizes(count: numBlocks, cursor: &cursor, meta: meta)
            return ParsedInode(mode: mode, mtime: mtime, uid: uid, gid: gid,
                               body: .file(FileRecord(blocksStart: blocksStart, blockSizes: blockSizes,
                                                      fileSize: fileSize, fragmentIndex: fragIndex, fragmentOffset: fragOffset)))

        case 3, 10: // Basic / Extended symlink
            let body = try meta.readBytes(from: &cursor, count: 8)
            let targetSize = Int(LittleEndian.uint32(body, at: 4))
            try Checked.size(UInt64(targetSize), limit: min(limits.maxTotalMetadataSize, 65_536))
            let targetBytes = try meta.readBytes(from: &cursor, count: targetSize)
            let target = String(decoding: targetBytes, as: UTF8.self)
            return ParsedInode(mode: mode, mtime: mtime, uid: uid, gid: gid, body: .symlink(target))

        case 4, 5, 6, 7, 11, 12, 13, 14:
            return ParsedInode(mode: mode, mtime: mtime, uid: uid, gid: gid, body: .other)

        default:
            throw KaitoError.malformed("SquashFS unknown inode type \(inodeType)")
        }
    }

    private static func blockCount(fileSize: UInt64, blockSize: UInt64, hasFragment: Bool, limits: ReadLimits) throws -> Int {
        guard fileSize > 0 else { return 0 }
        let count: UInt64 = hasFragment
            ? (fileSize / blockSize)
            : ((fileSize - 1) / blockSize + 1)
        guard count <= UInt64(limits.maxMetadataRecordCount) else {
            throw KaitoError.limitExceeded("SquashFS file block count")
        }
        return Int(count)
    }

    private static func readBlockSizes(count: Int, cursor: inout MetadataCursor, meta: MetadataCache) throws -> [UInt32] {
        guard count > 0 else { return [] }
        let bytes = try meta.readBytes(from: &cursor, count: count * 4)
        var sizes: [UInt32] = []
        sizes.reserveCapacity(count)
        for i in 0..<count {
            sizes.append(LittleEndian.uint32(bytes, at: i * 4))
        }
        return sizes
    }

    private static func loadIDTable(
        source: any ByteSource,
        superblock: Superblock,
        meta: MetadataCache,
        limits: ReadLimits
    ) throws -> [UInt32] {
        guard superblock.idCount > 0, superblock.idTableStart != invalidTableOffset else { return [] }
        let count = Int(superblock.idCount)
        let pointerCount = (count + 2_047) / 2_048
        let ptrEnd = try Checked.add(superblock.idTableStart, UInt64(pointerCount * 8))
        guard ptrEnd <= superblock.bytesUsed else { throw KaitoError.truncated }
        let ptrBytes = try readByteRange(source: source, offset: superblock.idTableStart, count: pointerCount * 8)

        var ids: [UInt32] = []
        ids.reserveCapacity(count)
        for i in 0..<pointerCount {
            let blockStart = LittleEndian.uint64(ptrBytes, at: i * 8)
            let block = try meta.loadBlock(at: blockStart)
            let remaining = count - ids.count
            let here = min(remaining, block.data.count / 4)
            for j in 0..<here {
                ids.append(LittleEndian.uint32(block.data, at: j * 4))
            }
        }
        return ids
    }

    private static func loadFragmentTable(
        source: any ByteSource,
        superblock: Superblock,
        meta: MetadataCache,
        limits: ReadLimits
    ) throws -> [FragmentEntry] {
        guard superblock.fragmentEntryCount > 0, superblock.fragmentTableStart != invalidTableOffset else { return [] }
        let count = Int(superblock.fragmentEntryCount)
        guard count <= limits.maxMetadataRecordCount else {
            throw KaitoError.limitExceeded("SquashFS fragment entry count")
        }
        let pointerCount = (count + 511) / 512
        let ptrEnd = try Checked.add(superblock.fragmentTableStart, UInt64(pointerCount * 8))
        guard ptrEnd <= superblock.bytesUsed else { throw KaitoError.truncated }
        let ptrBytes = try readByteRange(source: source, offset: superblock.fragmentTableStart, count: pointerCount * 8)

        var entries: [FragmentEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<pointerCount {
            let blockStart = LittleEndian.uint64(ptrBytes, at: i * 8)
            let block = try meta.loadBlock(at: blockStart)
            let remaining = count - entries.count
            let here = min(remaining, block.data.count / 16)
            guard here == min(remaining, 512) else {
                throw KaitoError.malformed("SquashFS fragment block is truncated")
            }
            for j in 0..<here {
                let base = j * 16
                let start = LittleEndian.uint64(block.data, at: base)
                let size = LittleEndian.uint32(block.data, at: base + 8)
                entries.append(FragmentEntry(start: start, size: size))
            }
        }
        return entries
    }

    // MARK: - Block Decompression

    fileprivate static func decompressBlock(
        source: any ByteSource,
        offset: UInt64,
        storedSize: UInt64,
        isUncompressed: Bool,
        compression: Compression,
        maximumOutput: Int,
        limits: ReadLimits
    ) throws -> [UInt8] {
        let end = try Checked.add(offset, storedSize)
        guard end <= source.length else { throw KaitoError.truncated }
        if isUncompressed {
            guard storedSize <= UInt64(maximumOutput) else {
                throw KaitoError.malformed("SquashFS uncompressed block exceeds limit")
            }
            return try readByteRange(source: source, offset: offset, count: Int(storedSize))
        }
        switch compression {
        case .gzip:
            let decoder = try DeflateDecompressor(source: source, offset: offset, compressedSize: storedSize, zlibWrapped: true)
            return try drain(decoder: decoder, maximumOutput: maximumOutput)
        case .xz:
            let view = try BoundedByteSource(source: source, baseOffset: offset, length: storedSize)
            let decoder = try XZDecompressor(source: view, limits: limits)
            return try drain(decoder: decoder, maximumOutput: maximumOutput)
        case .zstd:
            let view = try BoundedByteSource(source: source, baseOffset: offset, length: storedSize)
            let decoder = try ZstdDecompressor(source: view, limits: limits)
            return try drain(decoder: decoder, maximumOutput: maximumOutput)
        case .lz4:
            let raw = try readByteRange(source: source, offset: offset, count: Int(storedSize))
            return try LZ4BlockDecoder.decode(raw, history: [], maximumSize: maximumOutput)
        case .lzo:
            let raw = try readByteRange(source: source, offset: offset, count: Int(storedSize))
            return try LZO1XDecompressor.decode(raw, maximumLength: maximumOutput)
        case .lzma:
            let view = try BoundedByteSource(source: source, baseOffset: offset, length: storedSize)
            let header = try LZMAAloneHeader.read(source: view, limits: limits)
            let decoder = try LZMADecoder(
                source: view,
                offset: 13,
                compressedSize: Checked.sub(view.length, 13),
                properties: header.properties,
                expectedSize: header.uncompressedSize,
                dictionarySizeLimit: limits.maxDictionarySize
            )
            return try drain(decoder: decoder, maximumOutput: maximumOutput)
        }
    }

    private static func drain(decoder: any Decompressor, maximumOutput: Int) throws -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(min(maximumOutput, 16_384))
        var buf = [UInt8](repeating: 0, count: min(max(1, maximumOutput), 65_536))
        while !decoder.isFinished {
            let count = try buf.withUnsafeMutableBytes { try decoder.read(into: $0) }
            if count == 0 { break }
            guard result.count + count <= maximumOutput else {
                throw KaitoError.malformed("SquashFS decompressed block exceeds maximum size")
            }
            result.append(contentsOf: buf[..<count])
        }
        return result
    }

    // MARK: - Metadata Cache & Cursor

    private struct MetadataCursor {
        let tableStart: UInt64
        var blockOffset: UInt64
        var innerOffset: Int
    }

    private final class MetadataCache {
        struct Block {
            let data: [UInt8]
            let nextBlockFileOffset: UInt64
        }

        private let source: any ByteSource
        private let superblock: Superblock
        private let limits: ReadLimits
        private var cache: [UInt64: Block] = [:]
        private var cachedBytes: UInt64 = 0

        init(source: any ByteSource, superblock: Superblock, limits: ReadLimits) {
            self.source = source
            self.superblock = superblock
            self.limits = limits
        }

        func loadBlock(at fileOffset: UInt64) throws -> Block {
            if let hit = cache[fileOffset] { return hit }
            guard try Checked.add(fileOffset, 2) <= superblock.bytesUsed else { throw KaitoError.truncated }
            let header = try readByteRange(source: source, offset: fileOffset, count: 2)
            let rawWord = LittleEndian.uint16(header, at: 0)
            let isUncompressed = (rawWord & 0x8000) != 0
            let storedSize = UInt64(rawWord & 0x7FFF)
            guard storedSize > 0, storedSize <= UInt64(metadataBlockUnpackedMax) else {
                throw KaitoError.malformed("SquashFS metadata block size is invalid")
            }
            let dataStart = try Checked.add(fileOffset, 2)
            let nextOffset = try Checked.add(dataStart, storedSize)
            guard nextOffset <= superblock.bytesUsed else { throw KaitoError.truncated }
            let decoded = try SquashFSReader.decompressBlock(
                source: source,
                offset: dataStart,
                storedSize: storedSize,
                isUncompressed: isUncompressed,
                compression: superblock.compression,
                maximumOutput: metadataBlockUnpackedMax,
                limits: limits
            )
            let block = Block(data: decoded, nextBlockFileOffset: nextOffset)
            // Keep cache bounded by maxTotalMetadataSize
            if cachedBytes + UInt64(decoded.count) <= limits.maxTotalMetadataSize {
                cache[fileOffset] = block
                cachedBytes += UInt64(decoded.count)
            }
            return block
        }

        func readBytes(from cursor: inout MetadataCursor, count: Int) throws -> [UInt8] {
            guard count > 0 else { return [] }
            var output: [UInt8] = []
            output.reserveCapacity(count)
            var remaining = count
            var currentFileOffset = try Checked.add(cursor.tableStart, cursor.blockOffset)

            while remaining > 0 {
                let block = try loadBlock(at: currentFileOffset)
                guard cursor.innerOffset <= block.data.count else {
                    throw KaitoError.malformed("SquashFS metadata cursor out of bounds")
                }
                let available = block.data.count - cursor.innerOffset
                if available == 0 {
                    guard block.nextBlockFileOffset > currentFileOffset else {
                        throw KaitoError.malformed("SquashFS metadata block did not advance")
                    }
                    currentFileOffset = block.nextBlockFileOffset
                    cursor.blockOffset = try Checked.sub(currentFileOffset, cursor.tableStart)
                    cursor.innerOffset = 0
                    continue
                }
                let take = min(remaining, available)
                output.append(contentsOf: block.data[cursor.innerOffset..<(cursor.innerOffset + take)])
                cursor.innerOffset += take
                remaining -= take
                if cursor.innerOffset == block.data.count && remaining > 0 {
                    currentFileOffset = block.nextBlockFileOffset
                    cursor.blockOffset = try Checked.sub(currentFileOffset, cursor.tableStart)
                    cursor.innerOffset = 0
                }
            }
            return output
        }
    }

    // MARK: - File Data Streamer

    private final class SquashFSFileDecompressor: Decompressor {
        private let source: any ByteSource
        private let superblock: Superblock
        private let record: FileRecord
        private let fragments: [FragmentEntry]
        private let limits: ReadLimits

        private var blockIndex = 0
        private var dataCursor: UInt64
        private var emittedBytes: UInt64 = 0
        private var fragmentDone = false
        private var currentBuffer: [UInt8] = []
        private var currentOffset = 0
        private(set) var isFinished = false

        init(source: any ByteSource, superblock: Superblock, record: FileRecord, fragments: [FragmentEntry], limits: ReadLimits) {
            self.source = source
            self.superblock = superblock
            self.record = record
            self.fragments = fragments
            self.limits = limits
            self.dataCursor = record.blocksStart
        }

        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            guard !buffer.isEmpty, !isFinished else { return 0 }
            var total = 0
            while total < buffer.count {
                if currentOffset < currentBuffer.count {
                    let n = min(buffer.count - total, currentBuffer.count - currentOffset)
                    currentBuffer.withUnsafeBytes { src in
                        buffer.baseAddress!.advanced(by: total)
                            .copyMemory(from: src.baseAddress!.advanced(by: currentOffset), byteCount: n)
                    }
                    currentOffset += n
                    emittedBytes += UInt64(n)
                    total += n
                    if currentOffset == currentBuffer.count {
                        currentBuffer.removeAll(keepingCapacity: true)
                        currentOffset = 0
                    }
                    continue
                }
                if emittedBytes >= record.fileSize {
                    isFinished = true
                    break
                }
                try loadNextChunk()
            }
            return total
        }

        private func loadNextChunk() throws {
            let blockSize = UInt64(superblock.blockSize)
            if blockIndex < record.blockSizes.count {
                let word = record.blockSizes[blockIndex]
                blockIndex += 1
                let remainingFile = record.fileSize - emittedBytes
                let expectedOut = Int(min(blockSize, remainingFile))
                let storedSize = UInt64(word & 0x00FF_FFFF)
                let isUncompressed = (word & 0x0100_0000) != 0

                if storedSize == 0 {
                    // Sparse zero block
                    currentBuffer = [UInt8](repeating: 0, count: expectedOut)
                    currentOffset = 0
                    return
                }
                let blockStart = dataCursor
                dataCursor = try Checked.add(dataCursor, storedSize)
                let decoded = try SquashFSReader.decompressBlock(
                    source: source,
                    offset: blockStart,
                    storedSize: storedSize,
                    isUncompressed: isUncompressed,
                    compression: superblock.compression,
                    maximumOutput: Int(blockSize),
                    limits: limits
                )
                guard decoded.count == expectedOut else {
                    throw KaitoError.malformed("SquashFS data block size mismatch")
                }
                currentBuffer = decoded
                currentOffset = 0
                return
            }

            // Fragment tail
            guard !fragmentDone, record.fragmentIndex != SquashFSReader.noFragment else {
                throw KaitoError.malformed("SquashFS file data ended prematurely")
            }
            fragmentDone = true
            let fragIndex = Int(record.fragmentIndex)
            guard fragIndex < fragments.count else {
                throw KaitoError.malformed("SquashFS fragment index out of bounds")
            }
            let frag = fragments[fragIndex]
            let storedSize = UInt64(frag.size & 0x00FF_FFFF)
            let isUncompressed = (frag.size & 0x0100_0000) != 0
            let decoded = try SquashFSReader.decompressBlock(
                source: source,
                offset: frag.start,
                storedSize: storedSize,
                isUncompressed: isUncompressed,
                compression: superblock.compression,
                maximumOutput: Int(blockSize),
                limits: limits
            )
            let remainingFile = Int(record.fileSize - emittedBytes)
            let start = Int(record.fragmentOffset)
            guard start >= 0, start + remainingFile <= decoded.count else {
                throw KaitoError.malformed("SquashFS fragment slice out of bounds")
            }
            currentBuffer = Array(decoded[start..<(start + remainingFile)])
            currentOffset = 0
        }
    }
}
