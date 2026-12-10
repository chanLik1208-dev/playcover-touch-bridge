import Foundation

/// 封包型別，對應 host.py / FrameTap.m：0 = config、1 = 關鍵幀、2 = 差分幀、3 = keepalive。
enum PacketType: UInt8 {
    case config = 0
    case key = 1
    case delta = 2
    case keepalive = 3
}

struct Packet {
    var type: UInt8
    var pts: UInt64      // 微秒
    var payload: Data    // Annex-B
    var kind: PacketType? { PacketType(rawValue: type) }
}

enum PacketError: Error, Equatable {
    case badLength(UInt32)
}

/// 串流封包解析器：[4B 長度][1B 型別][8B pts][payload]，皆為大端序；長度 = 之後的位元組數（1 + 8 + payload）。
/// 和 index.html 一樣：長度小於 9 或大於 8,000,000 視為壞封包。
struct PacketParser {
    static let maxLength: UInt32 = 8_000_000
    private var buffer = Data()
    private var offset = 0   // 已消耗的位元組；用偏移避免每個封包都搬移整個緩衝

    /// 目前還沒湊成完整封包的位元組數。
    var pendingBytes: Int { buffer.count - offset }

    mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        offset = 0
    }

    /// 餵入新收到的資料，回傳所有已完整的封包。遇到壞長度時丟出錯誤（呼叫端應斷線重連）。
    mutating func feed(_ data: Data) throws -> [Packet] {
        buffer.append(data)
        var out: [Packet] = []
        while true {
            let available = buffer.count - offset
            if available < 4 { break }
            let base = buffer.startIndex + offset
            let length = (UInt32(buffer[base]) << 24) | (UInt32(buffer[base + 1]) << 16) | (UInt32(buffer[base + 2]) << 8) | UInt32(buffer[base + 3])
            if length < 9 || length > Self.maxLength { throw PacketError.badLength(length) }
            if available < 4 + Int(length) { break }
            var pts: UInt64 = 0
            for i in 0..<8 { pts = (pts << 8) | UInt64(buffer[base + 5 + i]) }
            let payload = Data(buffer[(base + 13)..<(base + 4 + Int(length))])
            out.append(Packet(type: buffer[base + 4], pts: pts, payload: payload))
            offset += 4 + Int(length)
        }
        // 消耗過半就壓縮緩衝，避免無限成長
        if offset > 0 && (offset == buffer.count || offset > 1 << 16) {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            offset = 0
        }
        return out
    }
}
