import Foundation

/// 手把狀態（和 GameController 無關，所以能在 macOS 上測）。buttons 是位元遮罩，順序和 Gamepad.m 一致。
struct PadState: Equatable {
    enum Button: Int, CaseIterable { case a, b, x, y, l1, r1, l3, r3, menu, options, home, up, down, left, right }

    var buttons = 0
    var lt = 0.0, rt = 0.0          // 0...1，類比
    var lx = 0.0, ly = 0.0          // -1...1
    var rx = 0.0, ry = 0.0

    mutating func set(_ b: Button, _ down: Bool) {
        if down { buttons |= 1 << b.rawValue } else { buttons &= ~(1 << b.rawValue) }
    }
    func isDown(_ b: Button) -> Bool { buttons & (1 << b.rawValue) != 0 }

    /// 取到小數 3 位、夾在合法範圍，並把很小的搖桿雜訊（< 0.5%）壓成 0，這樣「只有變動才送」不會被雜訊洗版。
    func normalized() -> PadState {
        func q(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
            guard v.isFinite else { return 0 }
            let r = (min(hi, max(lo, v)) * 1000).rounded() / 1000
            return abs(r) < 0.005 ? 0 : r
        }
        return PadState(buttons: buttons & ((1 << Button.allCases.count) - 1), lt: q(lt, 0, 1), rt: q(rt, 0, 1),
                        lx: q(lx, -1, 1), ly: q(ly, -1, 1), rx: q(rx, -1, 1), ry: q(ry, -1, 1))
    }
}

/// POST /input 的 pad 內容（緊湊鍵名）。c = 0 表示中斷連線。host.py 的 validate_pad 檢查同一組鍵。
struct PadWire: Encodable {
    var c: Int
    var nm: String?
    var b: Int?
    var lt: Double?, rt: Double?, lx: Double?, ly: Double?, rx: Double?, ry: Double?

    static let disconnect = PadWire(c: 0)
    init(c: Int) { self.c = c }
    init(_ s: PadState, name: String?) {
        c = 1
        nm = name.map { String($0.prefix(64)) }
        b = s.buttons; lt = s.lt; rt = s.rt; lx = s.lx; ly = s.ly; rx = s.rx; ry = s.ry
    }
}

/// 只在變動時送、沒變動時每秒送一次（keepalive，host 3 秒沒收到就當手把拔掉）。
struct PadGate {
    static let keepalive: TimeInterval = 1
    private(set) var lastSent: PadState?
    private(set) var lastSentAt = -Double.infinity
    private(set) var hostKnowsConnected = false

    /// 回傳這一刻要不要送；state 為 nil = 沒有手把。
    func due(_ state: PadState?, now: TimeInterval) -> Bool {
        guard let state else { return hostKnowsConnected }       // 剛拔掉：要告訴 host 一次
        return state != lastSent || now - lastSentAt >= Self.keepalive
    }

    mutating func sent(_ state: PadState?, now: TimeInterval) {
        lastSent = state
        lastSentAt = now
        hostKnowsConnected = state != nil
    }

    /// 送失敗：下一個 tick 再試（不更新時間，狀態沒變也會重送）
    mutating func failed() { lastSent = nil; lastSentAt = -Double.infinity }
}

/// host 回覆裡的遊戲觸覺事件。kind: impact | success | warning | error | selection | ch | pad
struct HapticEvent: Decodable, Equatable {
    var kind: String
    var intensity: Double
    var durationMs: Int
}
