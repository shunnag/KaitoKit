/// 直近に作った値を `capacity` 個まで持つ cache。同じ内容の member が続く書庫で、同じ `formatSpecific` などを
/// 作り直さず COW で共有するために、metadata の解析一回ごとに作る。
///
/// 置き換えは FIFO: 当たっても順番は変わらず、満杯なら最も古く入れた枠を捨てる。key は線形に比べるので容量は
/// 小さく保つ。当たった値はそのまま使われるため、key には値を決める要素をすべて入れる。
struct BoundedFIFOCache<Key: Equatable, Value> {
    let capacity: Int
    private var slots: [(key: Key, value: Value)] = []
    /// 満杯のとき次に捨てる枠。
    private var oldest = 0

    init(capacity: Int = 8) {
        precondition(capacity > 0)
        self.capacity = capacity
        slots.reserveCapacity(capacity)
    }

    func value(for key: Key) -> Value? {
        slots.first { $0.key == key }?.value
    }

    /// 既にある key は、順番を変えずに値だけを置き換える。
    mutating func insert(_ value: Value, for key: Key) {
        if let index = slots.firstIndex(where: { $0.key == key }) {
            slots[index].value = value
        } else {
            append(value, for: key)
        }
    }

    /// 無ければ `make` で作って入れる。`make` が投げたら何も入れない。
    mutating func value(for key: Key, orInsert make: () throws -> Value) rethrows -> Value {
        if let cached = value(for: key) { return cached }
        let value = try make()
        append(value, for: key)
        return value
    }

    private mutating func append(_ value: Value, for key: Key) {
        if slots.count < capacity {
            slots.append((key, value))
        } else {
            slots[oldest] = (key, value)
            oldest = (oldest + 1) % capacity
        }
    }
}
