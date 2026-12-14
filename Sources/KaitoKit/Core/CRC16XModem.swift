import Foundation

/// CRC-16/XMODEM（CRC-ITU-T）: 多項式 0x1021、初期値 0、入出力の反転なし。ECMA-167 3/7.2.6 の例:
/// 70 6A 77 → 3299。UDF の descriptor tag と MacBinary / BinHex の header・fork CRC が使う。
/// `CRC16` は反転する 0xA001（LHA・ARC）で別物。
enum CRC16XModem {
    private static let tables: [UInt16] = {
        var tables = [UInt16](repeating: 0, count: 8 * 256)
        for byte in 0..<256 {
            var crc = UInt16(byte) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
            tables[byte] = crc
        }
        for index in 256..<tables.count {
            let previous = tables[index - 256]
            tables[index] = (previous << 8) ^ tables[Int(previous >> 8)]
        }
        return tables
    }()

    static func checksum(_ bytes: some Sequence<UInt8>) -> UInt16 {
        tables.withUnsafeBufferPointer { table in
            var crc: UInt16 = 0
            if let result = bytes.withContiguousStorageIfAvailable({ buffer in
                var position = 0
                while position <= buffer.count - 8 {
                    let first = Int(buffer[position]) ^ Int(crc >> 8)
                    let second = Int(buffer[position + 1]) ^ Int(crc & 255)
                    let upper = table[1792 + first] ^ table[1536 + second]
                    let middle = table[1280 + Int(buffer[position + 2])] ^ table[1024 + Int(buffer[position + 3])]
                    let lower = table[768 + Int(buffer[position + 4])] ^ table[512 + Int(buffer[position + 5])]
                    let tail = table[256 + Int(buffer[position + 6])] ^ table[Int(buffer[position + 7])]
                    crc = upper ^ middle ^ lower ^ tail
                    position += 8
                }
                for byte in buffer[position...] { crc = (crc << 8) ^ table[Int(crc >> 8) ^ Int(byte)] }
                return crc
            }) { return result }
            for byte in bytes {
                crc = (crc << 8) ^ table[Int(crc >> 8) ^ Int(byte)]
            }
            return crc
        }
    }
}
