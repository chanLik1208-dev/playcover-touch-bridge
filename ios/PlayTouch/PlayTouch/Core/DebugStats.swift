import Foundation

// MARK: - 統計與時鐘同步的純數學（index.html 的 STATS 區塊用同一組測試向量：ios/tests/stats_vectors.json）

enum StatMath {
    /// 中位數（偶數個取中間兩個的平均）；空陣列回 nil
    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted(), m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
    }

    /// 第 95 百分位（nearest rank：第 ceil(0.95 n) 小的值）；空陣列回 nil
    static func p95(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        return s[(95 * s.count + 99) / 100 - 1]
    }
}

/// 只保留最近 capacity 筆
struct RollingStats {
    let capacity: Int
    private(set) var values: [Double] = []
    init(capacity: Int) { self.capacity = capacity }
    mutating func add(_ v: Double) {
        values.append(v)
        if values.count > capacity { values.removeFirst(values.count - capacity) }
    }
    var count: Int { values.count }
    var median: Double? { StatMath.median(values) }
    var p95: Double? { StatMath.p95(values) }
    var last: Double? { values.last }
}

/// 一次時鐘交換（單位：微秒）。t0 / t1 是手機時鐘：請求送出 / 回覆收到；server 是遊戲時鐘在回覆當下的讀數。
struct ClockSample: Codable, Equatable {
    var t0: Double
    var t1: Double
    var server: Double
    var rtt: Double { t1 - t0 }
}

/// NTP 式：最近 10 筆裡 RTT 最低的那筆（平手取最新）給出 offset = server − (t0 + t1) / 2，
/// 也就是「遊戲時鐘 = 手機時鐘 + offset」，誤差上限 ± RTT / 2。
struct ClockSync {
    private(set) var samples: [ClockSample] = []
    mutating func add(_ s: ClockSample) {
        samples.append(s)
        if samples.count > 10 { samples.removeFirst(samples.count - 10) }
    }
    var count: Int { samples.count }
    var best: ClockSample? {
        var b: ClockSample?
        for s in samples where b == nil || s.rtt <= b!.rtt { b = s }
        return b
    }
    var offset: Double? { best.map { $0.server - ($0.t0 + $0.t1) / 2 } }
    var rtt: Double? { best?.rtt }
    var rttMedian: Double? { StatMath.median(samples.map(\.rtt)) }
}

/// 擷取到顯示的延遲（微秒）：封包 pts + ptsBase = 遊戲時鐘上的擷取時間；顯示時間 + offset = 同一條時鐘上的顯示時間。
func latencyMicros(display: Double, offset: Double, ptsBase: Double, pts: Double) -> Double {
    display + offset - (ptsBase + pts)
}

/// 手機的單調時鐘，微秒
func nowMicros() -> Double { ProcessInfo.processInfo.systemUptime * 1_000_000 }

// MARK: - 要顯示 / 上傳的快照（欄位和 index.html 的 dbgSnapshot 相同）

struct DebugSnapshot: Codable, Equatable {
    struct Size: Codable, Equatable { var w: Int; var h: Int }
    struct Rtt: Codable, Equatable { var median: Double?; var best: Double?; var n: Int }
    struct Touch: Codable, Equatable { var median: Double?; var p95: Double?; var n: Int }
    struct Latency: Codable, Equatable { var median: Double?; var p95: Double?; var n: Int; var errorMs: Double? }
    var transport = ""
    var codec = ""
    var stream: Size?
    var render: Size?
    var targetFps = 0
    var rxFps: Double = 0
    var drawFps = 0
    var kbps = 0
    var keyframes = 0
    var late = 0
    var decoderErrors = 0
    var rttMs = Rtt(median: nil, best: nil, n: 0)
    var touchMs = Touch(median: nil, p95: nil, n: 0)
    var latencyMs = Latency(median: nil, p95: nil, n: 0, errorMs: nil)
    var hostWindow: Size?
    var sizes: ClientSizes?
}

/// 手機端的尺寸與顏色（欄位和 index.html 的 dbgSizes 相同）。view 是點，viewPx = view × scale。
struct ClientSizes: Codable, Equatable {
    struct Rect: Codable, Equatable { var x: Double; var y: Double; var w: Double; var h: Double }
    struct Dim: Codable, Equatable { var w: Double; var h: Double }
    var view: Dim
    var scale: Double
    var viewPx: Dim
    var decoded: DebugSnapshot.Size?
    var decodedColour: String?
    var contentRect: Rect
    var barsPx: Dim          // 每一側的 letterbox（像素）
}

/// host 的 GET /stats 裡 game 那一段（full 模式的編碼器統計）
struct MacStats: Decodable, Equatable {
    struct Ring: Decodable, Equatable { var avg: Double; var p95: Double; var max: Double; var n: Int }
    var encoderMs: Ring?
    var captureToSendMs: Ring?
    var encoderFps: Double?
    var presentFps: Double?       // 遊戲實際 present 主畫面的速率
    var displaySyncOff: Bool?     // fps > 60 時 Mac 端關掉了 displaySync
    var skippedBusy: Int?
    var droppedBackpressure: Int?
    var framesEncoded: Int?
    var keyframes: Int?
    var window: PixelSize?        // Mac 視窗內容區（點）
    var windowPx: PixelSize?      // 同上（像素）
    var backingScale: Double?
    var drawable: PixelSize?
    var encoded: PixelSize?
    var video: Video?
    struct Video: Decodable, Equatable {
        struct Enc: Decodable, Equatable {
            var codec: String?, profile: String?, level: String?, chroma: String?, bitDepth: Int?
            var primaries: String?, transfer: String?, matrix: String?, range: String?
        }
        var srcFormat: String?
        var srcBitsPerChannel: Int?
        var hdr: Bool?
        var clampedToSDR: Bool?
        var layerColorSpace: String?
        var encoder: Enc?
    }
}

struct PingReply: Decodable {
    var nowUs: Double
    var ptsBaseUs: Double?
}

/// 手機端的計數器和滾動統計。所有方法都可以從任何執行緒呼叫（串流 queue、主執行緒、網路回呼）。
final class DebugCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var byteEvents: [(t: Double, n: Int)] = []
    private var packetTimes: [Double] = []
    private var keyframes = 0, late = 0, decoderErrors = 0, healthLateSeen = 0
    private var clock = ClockSync()
    private var ptsBase: Double = 0
    private var touch = RollingStats(capacity: 50)
    private var latency = RollingStats(capacity: 100)

    func reset() {
        lock.lock(); defer { lock.unlock() }
        byteEvents = []; packetTimes = []; keyframes = 0; late = 0; decoderErrors = 0; healthLateSeen = 0
        clock = ClockSync(); ptsBase = 0; touch = RollingStats(capacity: 50); latency = RollingStats(capacity: 100)
    }

    func addBytes(_ n: Int, at t: Double = nowMicros()) {
        lock.lock(); defer { lock.unlock() }
        byteEvents.append((t, n))
        while let f = byteEvents.first, t - f.t > 3_000_000 { byteEvents.removeFirst() }
    }

    func addPacket(key: Bool, at t: Double = nowMicros()) {
        lock.lock(); defer { lock.unlock() }
        packetTimes.append(t)
        if key { keyframes += 1 }
        while let f = packetTimes.first, t - f > 3_000_000 { packetTimes.removeFirst() }
    }

    func addLate() { lock.lock(); late += 1; lock.unlock() }
    func addDecoderError() { lock.lock(); decoderErrors += 1; lock.unlock() }
    func addTouchRTT(ms: Double) { lock.lock(); touch.add(ms); lock.unlock() }

    func addPing(_ s: ClockSample, ptsBaseUs: Double) {
        lock.lock(); defer { lock.unlock() }
        clock.add(s)
        ptsBase = ptsBaseUs
    }

    /// 一張畫面送進顯示層的時候呼叫（pts = 封包的 pts，微秒）
    func addDisplay(ptsUs: Double, at display: Double = nowMicros()) {
        lock.lock(); defer { lock.unlock() }
        guard let offset = clock.offset else { return }
        let ms = latencyMicros(display: display, offset: offset, ptsBase: ptsBase, pts: ptsUs) / 1000
        if ms >= 0 && ms < 10_000 { latency.add(ms) }   // 負數或 10 秒以上 = 時鐘還沒對準 / 串流剛重啟，不採用
    }

    /// 自適應畫質每秒要的健康度。lateDelta = 自從上次呼叫以來新增的 late + decoder errors。
    func health(targetKbps: Int, targetFps: Int, at t: Double = nowMicros()) -> HealthSample {
        lock.lock(); defer { lock.unlock() }
        var s = HealthSample()
        let recent = clock.samples.suffix(3).map(\.rtt)
        s.rttMs = StatMath.median(Array(recent)).map { $0 / 1000 }
        s.rttBestMs = clock.rtt.map { $0 / 1000 }
        s.rxKbps = Int((Double(byteEvents.filter { t - $0.t < 2_000_000 }.reduce(0) { $0 + $1.n }) * 8 / 1000 / 2).rounded())
        s.targetKbps = targetKbps
        s.rxFps = Double(packetTimes.filter { t - $0 < 2_000_000 }.count) / 2
        s.targetFps = targetFps
        let total = late + decoderErrors
        s.lateDelta = max(0, total - healthLateSeen)
        healthLateSeen = total
        s.latencyMs = latency.count >= 5 ? latency.median : nil
        return s
    }

    /// 聲音要在抵達後多久播，才會和影像一起（毫秒）：影像從擷取到顯示的延遲（中位數）減掉這批聲音已經在路上花的時間。
    /// 時鐘還沒對準或還沒有影像延遲樣本就回 nil（呼叫端用最小緩衝）。音訊 pts 在 Mac 的 CLOCK_UPTIME_RAW 上（微秒）。
    func audioDelayMs(audioPtsUs: Double, at now: Double = nowMicros()) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let offset = clock.offset, latency.count >= 5, let video = latency.median else { return nil }
        let transitMs = (now + offset - audioPtsUs) / 1000
        guard transitMs > -50, transitMs < 2000 else { return nil }
        return video - transitMs
    }

    /// 傳輸 / 編碼等「不是計數器」的欄位由呼叫端填好 base，這裡補上計數器與統計。
    func fill(_ base: DebugSnapshot, drawFps: Int, at t: Double = nowMicros()) -> DebugSnapshot {
        lock.lock(); defer { lock.unlock() }
        var s = base
        let r1: (Double?) -> Double? = { $0.map { ($0 * 10).rounded() / 10 } }
        s.rxFps = (Double(packetTimes.filter { t - $0 < 2_000_000 }.count) / 2 * 10).rounded() / 10
        s.drawFps = drawFps
        s.kbps = Int((Double(byteEvents.filter { t - $0.t < 2_000_000 }.reduce(0) { $0 + $1.n }) * 8 / 1000 / 2).rounded())
        s.keyframes = keyframes; s.late = late; s.decoderErrors = decoderErrors
        s.rttMs = .init(median: r1(clock.rttMedian.map { $0 / 1000 }), best: r1(clock.rtt.map { $0 / 1000 }), n: clock.count)
        s.touchMs = .init(median: r1(touch.median), p95: r1(touch.p95), n: touch.count)
        s.latencyMs = .init(median: r1(latency.median), p95: r1(latency.p95), n: latency.count, errorMs: r1(clock.rtt.map { $0 / 2000 }))
        return s
    }
}

/// 畫面上的文字：mode 1 = 一行，2 = 完整。數字是「估計」的地方直接寫出來（誤差 ± RTT/2）。
enum DebugText {
    static func render(_ s: DebugSnapshot, mac: MacStats?, mode: Int) -> String {
        func f(_ v: Double?, _ unit: String = "") -> String { v.map { String(format: "%g", $0) + unit } ?? "-" }
        func size(_ z: DebugSnapshot.Size?) -> String { z.map { "\($0.w)×\($0.h)" } ?? "?" }
        if mode == 1 {
            return [s.codec.uppercased(), size(s.stream), "\(f(s.rxFps))/\(s.targetFps)fps", "\(s.kbps)kbps", "rtt \(f(s.rttMs.median, "ms"))",
                    "touch \(f(s.touchMs.median, "ms"))", "e2e ~\(f(s.latencyMs.median, "ms"))"].joined(separator: " · ")
        }
        var lines = [
            "Transport  \(s.transport)",
            "Video      \(s.codec.uppercased()) \(size(s.stream))  game render \(size(s.render))  target \(s.targetFps) fps",
            "Receive    \(f(s.rxFps)) fps in · \(s.drawFps) shown · \(s.kbps) kbps · keyframes \(s.keyframes) · late/dropped \(s.late) · decoder errors \(s.decoderErrors)",
            "Network    RTT median \(f(s.rttMs.median, " ms")) (best \(f(s.rttMs.best)))   touch median \(f(s.touchMs.median)) / p95 \(f(s.touchMs.p95, " ms")) (n=\(s.touchMs.n))",
            "Latency    capture→display median \(f(s.latencyMs.median)) / p95 \(f(s.latencyMs.p95, " ms"))  ESTIMATE ±\(f(s.latencyMs.errorMs, " ms")) (clock sync, RTT/2)",
        ]
        if let m = mac, let e = m.encoderMs, let c = m.captureToSendMs {
            lines.append("Mac        encode avg \(f(e.avg)) / p95 \(f(e.p95)) ms · capture→send \(f(c.avg)) / \(f(c.p95)) ms · \(f(m.encoderFps)) fps · game presents \(f(m.presentFps)) fps\(m.displaySyncOff == true ? " (vsync off)" : "") · busy skips \(m.skippedBusy ?? 0) · backpressure drops \(m.droppedBackpressure ?? 0)")
        } else {
            lines.append("Mac        " + (s.codec == "jpeg" ? "no encoder stats in minimal mode" : "waiting for stats…"))
        }
        if let m = mac, let w = m.window {
            lines.append("Window     Mac window \(w.text) pt = \(m.windowPx?.text ?? "?") px (x\(f(m.backingScale)))  drawable \(m.drawable?.text ?? "?")  encoded \(m.encoded?.text ?? "?")")
        } else if let w = s.hostWindow { lines.append("Window     Mac window \(size(w))") }
        if let z = s.sizes {
            let d: (ClientSizes.Dim) -> String = { "\(Int($0.w.rounded()))×\(Int($0.h.rounded()))" }
            let r = z.contentRect
            lines.append("Client     view \(d(z.view)) pt x\(f(z.scale)) = \(d(z.viewPx)) px · decoded \(size(z.decoded)) · touch rect \(d(.init(w: r.w, h: r.h))) @\(f(r.x)),\(f(r.y)) · letterbox \(f(z.barsPx.w))/\(f(z.barsPx.h)) px (x/y per side)")
        }
        if let v = mac?.video {
            var c = "Colour     game \(v.srcFormat ?? "?") \(v.srcBitsPerChannel ?? 0)-bit" + (v.hdr == true ? " HDR/10-bit" : " SDR") + (v.clampedToSDR == true ? " (clamped to SDR)" : "") + " · layer \(v.layerColorSpace ?? "-")"
            if let e = v.encoder {
                c += " · encoder \((e.codec ?? "?").uppercased()) \(e.profile ?? "-") L\(e.level ?? "-") \(e.chroma ?? "-") \(e.bitDepth ?? 0)-bit \(e.range ?? "-") · tags \(e.primaries ?? "-")/\(e.transfer ?? "-")/\(e.matrix ?? "-")"
            }
            if let dc = s.sizes?.decodedColour { c += " · decoded \(dc)" }
            lines.append(c)
        }
        return lines.joined(separator: "\n")
    }
}
