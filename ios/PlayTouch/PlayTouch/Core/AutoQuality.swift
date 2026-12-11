import Foundation

// 自適應畫質：預設「自動」。每秒看一次網路 / 解碼健康度，壅塞就降位元率（×0.7，最低 3 Mbps），降到底再降寬度一階；
// 連續 10 秒都健康就升回去（位元率 ×1.15，到上限才升寬度）。上限 = 使用者上限 / 50 Mbps / 手機原生寬度。
// 純計算、時間由呼叫端傳入，所以可以在 macOS 上用向量測試；index.html 的 AUTOQ 區塊是同一套邏輯（ios/tests/adaptive_vectors.json 兩邊共用）。

struct HealthSample: Codable, Equatable {
    var rttMs: Double?        // 最近幾次 ping 的中位數
    var rttBestMs: Double?    // 這次連線看過最低的 RTT
    var rxKbps = 0            // 收到的位元率（2 秒平均）
    var targetKbps = 0        // 目前請求的位元率
    var rxFps = 0.0
    var targetFps = 60
    var lateDelta = 0         // 這一秒內：太晚被丟掉的幀 + 解碼錯誤 + 顯示層來不及收的幀
    var latencyMs: Double?    // 擷取到顯示的延遲中位數（要時鐘已對準）
}

struct AutoQuality {
    static let widths = [640, 960, 1280, 1600, 1920, 2560]   // host 接受的寬度；0 = 原生（手機螢幕寬度）
    static let minBitrate = 3
    static let goodSecondsToStepUp = 10
    static let holdOffSeconds = 4.0

    private(set) var bitrate: Int          // Mbit/s
    private(set) var width = 0             // 0 = 原生
    private(set) var reason = "start"
    var maxBitrate: Int                    // 使用者上限與 50 的較小者
    var nativeWidth: Int                   // 手機畫面像素寬；0 = 不知道（升到 widths 最大值才算原生）

    private var congested = 0, good = 0
    private var lastChange = -Double.infinity
    private var latencyHistory: [Double] = []

    init(startBitrate: Int, maxBitrate: Int = 50, nativeWidth: Int = 0) {
        self.maxBitrate = min(50, max(Self.minBitrate, maxBitrate))
        self.nativeWidth = nativeWidth
        bitrate = min(self.maxBitrate, max(Self.minBitrate, startBitrate))
    }

    /// 寬度階梯（由小到大），最後一格 0 = 原生。手機寬度以下的 widths 加上原生。
    private var ladder: [Int] {
        let below = Self.widths.filter { nativeWidth == 0 || $0 < nativeWidth }
        return below + [0]
    }

    /// 這個寬度大概需要多少 Mbps 才不糊（原生 ≈ 25 Mbps，按寬度比例）
    private func need(_ w: Int) -> Int {
        let full = nativeWidth > 0 ? nativeWidth : 2560
        let px = w == 0 ? full : min(w, full)
        return min(maxBitrate, max(Self.minBitrate, Int((25.0 * Double(px) / Double(full)).rounded())))
    }

    /// 重設起點（換 codec、使用者重新選「自動」）
    mutating func reset(startBitrate: Int) {
        bitrate = min(maxBitrate, max(Self.minBitrate, startBitrate))
        width = 0; reason = "start"; congested = 0; good = 0; lastChange = -.infinity; latencyHistory = []
    }

    /// 回報原因（沒有壅塞時回 nil）
    private mutating func judge(_ s: HealthSample) -> String? {
        var why: String?
        if let rtt = s.rttMs, let best = s.rttBestMs, rtt > max(80, best * 2.5 + 20) {
            why = String(format: "rtt %.0f ms (best %.0f)", rtt, best)
        }
        if why == nil, s.lateDelta >= 3 { why = "\(s.lateDelta) late frames" }
        if let lat = s.latencyMs {
            latencyHistory.append(lat)
            if latencyHistory.count > 60 { latencyHistory.removeFirst() }
            let base = latencyHistory.min() ?? lat
            if why == nil, latencyHistory.count >= 5, lat > base + max(100, base * 1.5), lat > latencyHistory[latencyHistory.count - 4] + 20 {
                why = String(format: "latency %.0f ms rising (base %.0f)", lat, base)
            }
        }
        if why == nil, s.targetFps > 0, s.rxFps < 0.6 * Double(s.targetFps), s.targetKbps > 0, Double(s.rxKbps) > 0.7 * Double(s.targetKbps) {
            why = String(format: "%.0f fps at full bitrate", s.rxFps)
        }
        return why
    }

    /// 每秒一次。回傳 true = bitrate / width 改了，呼叫端要 POST /settings。
    mutating func update(_ s: HealthSample, now: Double) -> Bool {
        let problem = judge(s)
        if let problem {
            congested += 1; good = 0
            if congested >= 2, now - lastChange >= Self.holdOffSeconds, stepDown(problem) { lastChange = now; congested = 0; return true }
            return false
        }
        congested = 0
        good += 1
        if good >= Self.goodSecondsToStepUp {
            good = 0
            if stepUp() { lastChange = now; return true }
            reason = "steady"
        }
        return false
    }

    private mutating func stepDown(_ why: String) -> Bool {
        if bitrate > Self.minBitrate {
            bitrate = max(Self.minBitrate, Int((Double(bitrate) * 0.7).rounded()))
            reason = "congestion: " + why
            return true
        }
        let steps = ladder
        let index = steps.firstIndex(of: width) ?? steps.count - 1
        if index > 0 {
            width = steps[index - 1]
            reason = "congestion at \(Self.minBitrate) Mbps: " + why
            return true
        }
        return false
    }

    private mutating func stepUp() -> Bool {
        let steps = ladder
        let index = steps.firstIndex(of: width) ?? steps.count - 1
        if index < steps.count - 1 {   // 位元率夠這一階寬度了才升寬度，否則先升位元率
            let next = steps[index + 1]
            if bitrate >= need(next) { width = next; reason = "healthy 10 s: wider"; return true }
        }
        if bitrate < maxBitrate {
            bitrate = min(maxBitrate, max(bitrate + 1, Int((Double(bitrate) * 1.15).rounded())))
            reason = "healthy 10 s: more bitrate"
            return true
        }
        if index < steps.count - 1 { width = steps[index + 1]; reason = "healthy 10 s: wider"; return true }
        return false
    }

    /// 除錯行：「auto: 18 Mbps 2560px — reason」。`pixels` = 目前實際的串流寬度（原生時用）
    func summary(pixels: Int) -> String {
        "auto: \(bitrate) Mbps \(width == 0 ? pixels : width)px — \(reason)"
    }
}
