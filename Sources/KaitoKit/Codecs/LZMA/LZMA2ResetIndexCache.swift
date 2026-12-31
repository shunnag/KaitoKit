// 7z の reader が folder ごとに保持する。直列判定と失敗も保存し、非 solid entry の
// factory 再作成・coordinator の再開・後方 seek が同じ走査結果を共用する。
final class LZMA2ResetIndexCache {
    // 旧名: SevenZipLZMA2ResetIndexCache

    // success(nil) は並列探索の上限内に第 2 の reset がなかった意味で、点がない意味ではない。
    var index: Result<[LZMA2ResetPoint]?, Error>?
    // 観測点は offset < coverage の辞書 reset 点をすべて含み、それ以外を含まない。
    // cache は reader の隔離ドメイン内だけで使うので lock は不要。並列 unit の static
    // factory は observer を持たず、prefetch の葉はそれぞれ専用 cache を作る。
    private(set) var observedPoints: [LZMA2ResetPoint] = []
    private(set) var observedCoverage: UInt64 = 0
    private(set) var observationFrozen = false

    enum ObservedLookup: Equatable { case uncovered, covered(LZMA2ResetPoint?) }

    func observe(point: LZMA2ResetPoint?, chunkStart: UInt64, chunkEnd: UInt64, maximumPointCount: Int) {
        guard !observationFrozen, chunkStart <= observedCoverage else { return }
        if let point, observedPoints.last.map({ point.uncompressedOffset > $0.uncompressedOffset }) ?? true {
            guard observedPoints.count < maximumPointCount else {
                observationFrozen = true
                return
            }
            observedPoints.append(point)
        }
        observedCoverage = max(observedCoverage, chunkEnd)
    }

    func observedRestartPoint(atOrBefore target: UInt64) -> ObservedLookup {
        guard target < observedCoverage else { return .uncovered }
        var lower = 0, upper = observedPoints.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if observedPoints[middle].uncompressedOffset <= target { lower = middle + 1 }
            else { upper = middle }
        }
        while lower > 0 {
            lower -= 1
            if observedPoints[lower].isRestartable { return .covered(observedPoints[lower]) }
        }
        return .covered(nil)
    }
    var parallelUnits: Result<[ParallelIndependentDecompressor.Unit]?, Error>?
}
