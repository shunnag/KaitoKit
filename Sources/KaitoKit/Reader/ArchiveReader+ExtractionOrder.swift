extension ArchiveReader {
    /// Indices of ``entries`` in a safe order for extracting the whole archive.
    ///
    /// Every index appears once. Entries other than directories keep the archive order, with two
    /// exceptions: a hard link whose target comes later in the archive follows all of them, and
    /// resource forks (files whose path ends in `..namedfork/rsrc`) follow the hard links, because
    /// replacing a data file discards its existing resource fork. Directories come last, deepest first,
    /// so that creating their children does not change the permissions and dates restored for them.
    ///
    /// Pass each entry to ``extract(_:to:options:)`` on this reader with the same directory. If an
    /// entry fails, the remaining ones can still be extracted in this order.
    ///
    /// ```swift
    /// for index in reader.extractionOrder() {
    ///     _ = try reader.extract(reader.entries[index], to: directory)
    /// }
    /// ```
    public func extractionOrder() -> [Int] { Self.extractionOrder(of: entries) }

    static func extractionOrder(of entries: [ArchiveEntry]) -> [Int] {
        var order: [Int] = []
        order.reserveCapacity(entries.count)
        var forwardLinks: [Int] = []
        var resourceForks: [Int] = []
        var directories: [(index: Int, depth: Int)] = []
        for entry in entries {
            if entry.kind == .directory {
                directories.append((entry.index, entry.pathComponents.count))
            } else if isResourceFork(entry) {
                // data fork の renameat は inode を置換するため、全 data / hard link の後に書く。
                resourceForks.append(entry.index)
            } else if isForwardHardLink(entry) {
                // 前方参照は実体の展開後まで待ち、既存の後方参照の順序を保つ。
                forwardLinks.append(entry.index)
            } else {
                order.append(entry.index)
            }
        }
        // 子の作成を終えてから、directory の最終 mode / mtime を復元する。
        directories.sort { $0.depth != $1.depth ? $0.depth > $1.depth : $0.index < $1.index }
        order += forwardLinks
        order += resourceForks
        order += directories.map { $0.index }
        return order
    }

    // Extractor と同じ判定。formatSpecific["fork"] でなく path の末尾だけを見る。
    private static func isResourceFork(_ entry: ArchiveEntry) -> Bool {
        entry.kind == .file && entry.pathComponents.suffix(2).elementsEqual(["..namedfork", "rsrc"])
    }

    private static func isForwardHardLink(_ entry: ArchiveEntry) -> Bool {
        guard entry.kind == .hardlink, let target = entry.formatSpecific["hardLinkTargetIndex"].flatMap(Int.init) else { return false }
        return target > entry.index
    }
}
