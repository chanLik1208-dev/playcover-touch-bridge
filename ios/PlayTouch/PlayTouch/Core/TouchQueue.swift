import Foundation

struct TouchEvent: Codable, Equatable {
    var id: Int
    var phase: String   // down | move | up | cancel
    var x: Double
    var y: Double
}

/// 觸控事件佇列。和 index.html 一樣：連續同一根手指的 move 只保留最新座標。
struct TouchQueue {
    private(set) var items: [TouchEvent] = []
    var isEmpty: Bool { items.isEmpty }

    mutating func push(_ e: TouchEvent) {
        if e.phase == "move", let last = items.last, last.id == e.id, last.phase == "move" {
            items[items.count - 1].x = e.x
            items[items.count - 1].y = e.y
        } else {
            items.append(e)
        }
    }

    /// 一次最多取 32 個（host.py 的請求上限 16000 位元組，index.html 同樣用 32）
    mutating func take(_ n: Int = 32) -> [TouchEvent] {
        let batch = Array(items.prefix(n))
        items.removeFirst(batch.count)
        return batch
    }

    mutating func removeAll() { items.removeAll() }
}

/// 為每個 UITouch（以不透明的鍵代表）配置 0..9 的穩定 id，最多 10 根手指。
struct FingerTable<Key: Hashable> {
    static var maxFingers: Int { 10 }
    private var ids: [Key: Int] = [:]
    var count: Int { ids.count }

    /// 新手指：回傳最小的空閒 id；已經有或已滿 10 根則回傳 nil。
    mutating func allocate(_ key: Key) -> Int? {
        if ids[key] != nil || ids.count >= Self.maxFingers { return nil }
        let used = Set(ids.values)
        var id = 0
        while used.contains(id) { id += 1 }
        ids[key] = id
        return id
    }

    func id(for key: Key) -> Int? { ids[key] }

    @discardableResult
    mutating func release(_ key: Key) -> Int? { ids.removeValue(forKey: key) }

    mutating func removeAll() { ids.removeAll() }
}

/// 以內容矩形（aspect-fit 後的畫面區域）把點座標換成 0..1。
enum ContentRect {
    /// 把寬高比為 aspect 的畫面放進 bounds，置中、不放大超出（letterbox）
    static func fit(aspect: Double, in bounds: CGRect) -> CGRect {
        guard aspect > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        var w = bounds.width, h = w / aspect
        if h > bounds.height { h = bounds.height; w = h * aspect }
        return CGRect(x: bounds.minX + (bounds.width - w) / 2, y: bounds.minY + (bounds.height - h) / 2, width: w, height: h)
    }

    static func normalize(_ p: CGPoint, in r: CGRect) -> (x: Double, y: Double) {
        guard r.width > 0, r.height > 0 else { return (0, 0) }
        let x = min(1, max(0, Double((p.x - r.minX) / r.width)))
        let y = min(1, max(0, Double((p.y - r.minY) / r.height)))
        return ((x * 100_000).rounded() / 100_000, (y * 100_000).rounded() / 100_000)
    }
}
