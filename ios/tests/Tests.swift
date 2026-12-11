// PlayTouch iOS client tests (macOS command line, no XCTest). They compile the app's Core/*.swift directly.
//
//   sh ios/tests/run_ios_tests.sh
//
// 1. unit:    PacketParser framing, Annex-B -> AVCC, Link parsing, TouchQueue / FingerTable / ContentRect
// 2. codec:   real VideoToolbox H.264 + HEVC encode -> FrameTap packet format -> parser -> VideoAssembler -> decode
// 3. live:    (arguments: full <https url> | minimal <http url>) the real PlayTouchAPI / StreamReceiver / PlaySession
//             against host.py (ios/tests/live_host.py) relaying the real FrameTap output.
import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import CoreGraphics

var failures = 0
func check(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if cond() { print("ok:   \(msg)") } else { failures += 1; print("FAIL: \(msg)") }
}

// MARK: - helpers

func packetBytes(type: UInt8, pts: UInt64, payload: Data) -> Data {
    var d = Data()
    var len = UInt32(9 + payload.count).bigEndian
    withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
    d.append(type)
    var p = pts.bigEndian
    withUnsafeBytes(of: &p) { d.append(contentsOf: $0) }
    d.append(payload)
    return d
}

/// 解碼 CMSampleBuffer，回傳每張畫面中心點的 (R,G,B,寬)
final class FrameDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private(set) var frames: [(r: Int, g: Int, b: Int, w: Int)] = []
    private let lock = NSLock()

    func decode(_ sb: CMSampleBuffer) {
        guard let fd = CMSampleBufferGetFormatDescription(sb) else { return }
        if session == nil || (format != nil && !CMFormatDescriptionEqual(fd, otherFormatDescription: format!)) {
            if let s = session { VTDecompressionSessionWaitForAsynchronousFrames(s); VTDecompressionSessionInvalidate(s) }
            var s: VTDecompressionSession?
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                         imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
            session = s
            format = fd
        }
        guard let session else { return }
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            guard status == noErr, let image else { return }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image), bpr = CVPixelBufferGetBytesPerRow(image)
            guard let base = CVPixelBufferGetBaseAddress(image) else { return }
            let px = base.advanced(by: (h / 2) * bpr + (w / 2) * 4).assumingMemoryBound(to: UInt8.self)
            self.lock.lock(); self.frames.append((Int(px[2]), Int(px[1]), Int(px[0]), w)); self.lock.unlock()
        }
    }

    func finish() {
        if let s = session { VTDecompressionSessionWaitForAsynchronousFrames(s); VTDecompressionSessionInvalidate(s) }
        session = nil
    }

    var snapshot: [(r: Int, g: Int, b: Int, w: Int)] { lock.lock(); defer { lock.unlock() }; return frames }
}

func sawColours(_ f: [(r: Int, g: Int, b: Int, w: Int)]) -> (r: Bool, g: Bool, b: Bool) {
    (f.contains { $0.r > 200 && $0.g < 70 && $0.b < 70 }, f.contains { $0.g > 200 && $0.r < 70 && $0.b < 70 }, f.contains { $0.b > 200 && $0.r < 70 && $0.g < 70 })
}

// MARK: - 1. unit

func unitTests() {
    print("== unit ==")
    // PacketParser
    let a = packetBytes(type: 0, pts: 0, payload: Data([1, 0, 0, 0, 1, 0x67, 1, 2]))
    let b = packetBytes(type: 1, pts: 0x0102030405060708, payload: Data(repeating: 7, count: 500))
    let c = packetBytes(type: 3, pts: 0, payload: Data())          // keepalive (長度 9)
    let stream = a + b + c
    var parser = PacketParser()
    var got = try! parser.feed(stream)
    check(got.count == 3 && got[0].type == 0 && got[1].type == 1 && got[2].type == 3, "parses 3 packets from one buffer")
    check(got[1].pts == 0x0102030405060708 && got[1].payload.count == 500 && got[2].payload.isEmpty, "pts big-endian, payload length, empty keepalive payload")
    parser = PacketParser()
    got = []
    for byte in stream { got += try! parser.feed(Data([byte])) }
    check(got.count == 3 && got[0].payload == Data([1, 0, 0, 0, 1, 0x67, 1, 2]), "byte-by-byte feed gives the same packets")
    parser = PacketParser()
    got = try! parser.feed(stream.prefix(20)) + parser.feed(stream.dropFirst(20))
    check(got.count == 3 && parser.pendingBytes == 0, "split mid-packet then rest")
    var big = PacketParser()
    var total = 0
    for _ in 0..<300 { total += try! big.feed(packetBytes(type: 2, pts: 1, payload: Data(repeating: 9, count: 1000))).count }
    check(total == 300 && big.pendingBytes == 0, "many packets, buffer compacts")
    var bad = PacketParser()
    do { _ = try bad.feed(Data([0, 0, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8])); check(false, "length 8 rejected") } catch { check(error as? PacketError == .badLength(8), "length < 9 rejected") }
    bad = PacketParser()
    do { _ = try bad.feed(Data([0x00, 0x7A, 0x12, 0x01, 1])); check(false, "huge length rejected") } catch { check(true, "length > 8,000,000 rejected") }

    // Annex-B
    let sc4 = Data([0, 0, 0, 1]), sc3 = Data([0, 0, 1])
    let n1 = Data([0x67, 1, 2, 3]), n2 = Data([0x68, 9]), n3 = Data([0x65, 0, 5, 6])
    let annex = sc4 + n1 + sc4 + n2 + sc3 + n3
    check(H264.splitAnnexB(annex) == [n1, n2, n3], "splitAnnexB handles 4- and 3-byte start codes")
    let avcc = H264.toAVCC(annex)
    var expect = Data()
    for n in [n1, n2, n3] { var l = UInt32(n.count).bigEndian; withUnsafeBytes(of: &l) { expect.append(contentsOf: $0) }; expect.append(n) }
    check(avcc == expect, "toAVCC = 4-byte big-endian lengths + NAL bytes")
    check(H264.toAVCC(Data()).isEmpty && H264.splitAnnexB(Data([1, 2, 3])).isEmpty, "empty / no start code input")
    check(H264.splitAnnexB(sc4 + Data([0x41, 0, 0, 0x80])) == [Data([0x41, 0, 0, 0x80])], "trailing zero bytes inside a NAL are kept")
    check(VideoConfig.parse(Data([1, 0, 0, 0, 1, 0x67]))?.codec == .h264 && VideoConfig.parse(Data([2, 0, 0, 0, 1, 0x40]))?.codec == .hevc
          && VideoConfig.parse(Data([0, 0, 0, 1, 0x67]))?.codec == .h264 && VideoConfig.parse(Data([0, 0, 0, 1, 0x67]))?.annexB.count == 5, "config codec byte: 1 = h264, 2 = hevc, legacy (0x00 start) = h264")

    // Link
    let l = Link.parse("  https://192.168.1.5:19470/#0123456789abcdef  \n")
    check(l == Link(scheme: "https", host: "192.168.1.5", port: 19470, token: "0123456789abcdef"), "Link.parse https with fragment token")
    check(Link.parse("http://10.0.0.2/#abcdefgh12")?.port == 19470, "default port 19470")
    check(Link.parse("https://192.168.1.5:19470/") == nil && Link.parse("ftp://x/#abcdefgh12") == nil && Link.parse("hello") == nil && Link.parse("https://h:19470/#short") == nil, "rejects missing token / bad scheme / junk")
    check(l?.baseURL.absoluteString == "https://192.168.1.5:19470", "baseURL")

    // TouchQueue / FingerTable / ContentRect
    var q = TouchQueue()
    q.push(.init(id: 0, phase: "down", x: 0.1, y: 0.1))
    q.push(.init(id: 0, phase: "move", x: 0.2, y: 0.2)); q.push(.init(id: 0, phase: "move", x: 0.3, y: 0.3))
    q.push(.init(id: 1, phase: "move", x: 0.5, y: 0.5)); q.push(.init(id: 0, phase: "move", x: 0.4, y: 0.4))
    check(q.items.count == 4 && q.items[1].x == 0.3, "moves of the same finger coalesce only when adjacent")
    q.push(.init(id: 0, phase: "up", x: 0.4, y: 0.4))
    check(q.take(2).count == 2 && q.take(32).count == 3 && q.isEmpty, "take() batches")
    var table = FingerTable<Int>()
    let ids = (100..<110).map { table.allocate($0) }
    check(ids == (0..<10).map { Optional($0) } && table.allocate(200) == nil, "10 stable ids 0..9, 11th finger refused")
    table.release(103); table.release(105)
    check(table.allocate(300) == 3 && table.allocate(301) == 5 && table.id(for: 100) == 0, "lowest free id is reused, others unchanged")
    let r = ContentRect.fit(aspect: 16.0 / 9.0, in: CGRect(x: 0, y: 0, width: 2622, height: 1206))
    check(abs(r.height - 1206) < 0.01 && abs(r.width - 1206 * 16 / 9) < 0.01 && abs(r.midX - 1311) < 0.01, "aspect-fit letterbox (pillarbox) rect")
    let p = ContentRect.normalize(CGPoint(x: r.minX + r.width / 4, y: r.minY + r.height * 0.75), in: r)
    check(p.x == 0.25 && p.y == 0.75, "touch maps through the content rect")
    check(ContentRect.normalize(CGPoint(x: -50, y: 5000), in: r) == (0, 1), "positions clamp to 0..1")
    viewportTests()
    statsTests()
    textTests()
    daemonTests()
}

// 除錯資訊的數學：ios/tests/stats_vectors.json 和 index.html 的 STATS 區塊共用（node 端見 stats_check.mjs）
func statsTests() {
    struct V: Decodable {
        struct Med: Decodable { var `in`: [Double]; var out: Double? }
        struct Roll: Decodable { var capacity: Int; var adds: [Double]; var values: [Double]; var median: Double?; var p95: Double?; var last: Double? }
        struct Clock: Decodable { var name: String; var samples: [ClockSample]; var offset: Double?; var rtt: Double?; var rttMedian: Double? }
        struct Lat: Decodable { var displayUs: Double; var offset: Double; var ptsBaseUs: Double; var pts: Double; var expectUs: Double }
        var median: [Med]; var p95: [Med]; var rolling: [Roll]; var clock: [Clock]; var latency: [Lat]
    }
    guard let data = FileManager.default.contents(atPath: "ios/tests/stats_vectors.json"), let v = try? JSONDecoder().decode(V.self, from: data) else {
        check(false, "stats vectors load (run from the project root)"); return
    }
    check(v.median.allSatisfy { StatMath.median($0.in) == $0.out }, "stats: median over \(v.median.count) vectors (odd, even, empty, outlier)")
    check(v.p95.allSatisfy { StatMath.p95($0.in) == $0.out }, "stats: p95 (nearest rank) over \(v.p95.count) vectors")
    for r in v.rolling {
        var s = RollingStats(capacity: r.capacity)
        r.adds.forEach { s.add($0) }
        check(s.values == r.values && s.median == r.median && s.p95 == r.p95 && s.last == r.last, "stats: rolling window of \(r.capacity) after \(r.adds.count) adds keeps \(r.values)")
    }
    for c in v.clock {
        var sync = ClockSync()
        c.samples.forEach { sync.add($0) }
        check(sync.offset == c.offset && sync.rtt == c.rtt && sync.rttMedian == c.rttMedian, "stats: clock sync: \(c.name) (offset \(sync.offset.map { "\($0)" } ?? "nil"), best rtt \(sync.rtt.map { "\($0)" } ?? "nil"))")
    }
    check(v.latency.allSatisfy { latencyMicros(display: $0.displayUs, offset: $0.offset, ptsBase: $0.ptsBaseUs, pts: $0.pts) == $0.expectUs }, "stats: latency = display + offset - (ptsBase + pts)")

    // 計數器：位元率 / fps 看最近 2 秒，延遲要等時鐘同步後才有
    let c = DebugCounters()
    let t = 100_000_000.0
    for i in 0..<120 { c.addPacket(key: i % 60 == 0, at: t + Double(i) * 16_667); c.addBytes(5_000, at: t + Double(i) * 16_667) }
    var snap = c.fill(DebugSnapshot(), drawFps: 58, at: t + 1_990_000)
    check(snap.keyframes == 2 && abs(snap.rxFps - 60) < 1 && snap.kbps == 2400 && snap.drawFps == 58, "counters: 120 packets of 5000 bytes in 2 s -> \(snap.rxFps) fps, \(snap.kbps) kbps, \(snap.keyframes) keyframes")
    c.addDisplay(ptsUs: 5_000, at: t)
    check(c.fill(DebugSnapshot(), drawFps: 0, at: t).latencyMs.n == 0, "counters: no latency sample before the clock is synchronised")
    c.addPing(ClockSample(t0: t, t1: t + 4_000, server: t + 2_000 + 7_000_000), ptsBaseUs: t + 7_000_000)   // game clock = phone clock + 7 s, RTT 4 ms
    c.addDisplay(ptsUs: 10_000, at: t + 52_000)   // captured at ptsBase + 10 ms (game) = 7 s + t + 10 ms; shown at t + 52 ms (+7 s) -> 42 ms
    c.addDisplay(ptsUs: 10_000, at: t + 1_000)     // before it was captured: rejected
    c.addTouchRTT(ms: 8); c.addTouchRTT(ms: 12)
    snap = c.fill(DebugSnapshot(), drawFps: 0, at: t + 100_000)
    check(snap.latencyMs.n == 1 && snap.latencyMs.median == 42 && snap.latencyMs.errorMs == 2 && snap.rttMs.median == 4 && snap.touchMs.median == 10, "counters: latency 42 ms (±2 ms from RTT 4 ms), touch RTT median 10 ms")
    var text = DebugSnapshot(); text.codec = "h264"; text.transport = "HTTPS chunked /stream"; text.targetFps = 60
    let line = DebugText.render(snap, mac: nil, mode: 1), full = DebugText.render(text, mac: MacStats(encoderMs: .init(avg: 3.1, p95: 5.2, max: 7, n: 90), captureToSendMs: .init(avg: 4.8, p95: 7, max: 9, n: 90), encoderFps: 60, skippedBusy: 3, droppedBackpressure: 0, framesEncoded: 100, keyframes: 2), mode: 2)
    check(!line.contains("\n") && line.contains("e2e ~42ms") && full.contains("ESTIMATE ±") && full.contains("encode avg 3.1 / p95 5.2 ms") && full.contains("busy skips 3"), "debug text: one line has e2e, the full view says ESTIMATE and shows the Mac encoder numbers")
}

// 自適應畫面：ios/tests/viewport_vectors.json 是和 index.html `viewportPx` 共用的測試向量（node 端見 viewport_check.mjs）
func viewportTests() {
    struct Vector: Decodable { var name: String; var w: Double; var h: Double; var scale: Double; var expect: ViewportSize? }
    extension_check: do {
        guard let data = FileManager.default.contents(atPath: "ios/tests/viewport_vectors.json"), let vectors = try? JSONDecoder().decode([Vector].self, from: data) else {
            check(false, "viewport vectors load (run from the project root)"); break extension_check
        }
        for v in vectors {
            let got = Viewport.pixels(size: CGSize(width: v.w, height: v.h), scale: CGFloat(v.scale))
            check(got == v.expect, "viewport: \(v.name) -> \(got.map { "\($0.w)x\($0.h)" } ?? "nil")")
        }
        check(vectors.count >= 10, "viewport vectors: \(vectors.count) cases")
    }
    let st = try! JSONDecoder().decode(HostStatus.self, from: Data(#"{"ok":true,"windowReady":1,"window":{"w":1470,"h":676},"drawable":{"w":3820,"h":1756},"encoded":{"w":640,"h":294}}"#.utf8))
    check(st.window == PixelSize(w: 1470, h: 676) && st.drawable?.text == "3820×1756" && st.encoded?.h == 294, "HostStatus decodes window / drawable / encoded sizes")
    let older = try! JSONDecoder().decode(HostStatus.self, from: Data(#"{"windowReady":1,"width":1,"height":1}"#.utf8))
    check(older.window == nil && older.drawable == nil && older.encoded == nil, "an older host without the sizes decodes to nil")
}

// 文字 diff（和 index.html 的 kbDiff 用同一組向量，見 ios/tests/textdiff_check.mjs）
func textTests() {
    func ops(_ a: String, _ b: String) -> [TextOp] { TextDiff.ops(from: a, to: b) }
    check(ops("", "abc") == [TextOp(insert: "abc")], "text diff: typing into an empty field is one insert")
    check(ops("abc", "abcd") == [TextOp(insert: "d")], "text diff: append one character")
    check(ops("abcd", "abc") == [TextOp(backspace: 1)], "text diff: delete the last character")
    check(ops("abc", "abc").isEmpty, "text diff: no change, no ops")
    check(ops("hello", "help") == [TextOp(insert: "p", backspace: 2)], "text diff: replace the tail = backspace + insert in one op")
    check(ops("abc", "") == [TextOp(backspace: 3)], "text diff: clearing the field")
    check(ops("好", "你好") == [TextOp(insert: "你好", backspace: 1)], "text diff: no common prefix")
    check(ops("a😀", "a") == [TextOp(backspace: 1)], "text diff: an emoji (2 UTF-16 units) is one backspace")
    check(ops("e\u{301}", "") == [TextOp(backspace: 1)], "text diff: a combining sequence is one backspace")
    check(ops("🇯🇵🇹🇼", "🇯🇵") == [TextOp(backspace: 1)], "text diff: a flag (2 scalars) is one backspace")
    check(ops("ab", "ab😀").first == TextOp(insert: "😀"), "text diff: insert an emoji")
    let longText = String(repeating: "x", count: 1300)
    let longOps = ops("", longText)
    check(longOps.count == 3 && longOps.allSatisfy { ($0.insert?.utf16.count ?? 0) <= 512 } && TextDiff.apply(longOps, to: "") == longText, "text diff: 1300 characters split into inserts of at most 512 UTF-16 units")
    let emojiText = String(repeating: "😀", count: 300)   // 600 UTF-16 units
    let emojiOps = ops("", emojiText)
    check(emojiOps.count == 2 && emojiOps.allSatisfy { ($0.insert?.utf16.count ?? 0) <= 512 } && TextDiff.apply(emojiOps, to: "") == emojiText, "text diff: chunks never split a surrogate pair")
    let wipe = ops(String(repeating: "y", count: 1100), "z")
    check(wipe == [TextOp(backspace: 512), TextOp(backspace: 512), TextOp(insert: "z", backspace: 76)], "text diff: 1100 backspaces split at 512, insert joins the last one (\(wipe))")
    // 隨機：套用 diff 後一定等於目標字串，每個操作都在上限內
    var rng = SystemRandomNumberGenerator()
    let alphabet: [String] = ["a", "b", "好", "😀", "e\u{301}", "🇯🇵", " ", "\n"]
    var okRandom = true
    for _ in 0..<500 {
        let a = (0..<Int.random(in: 0...12, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }.joined()
        let b = (0..<Int.random(in: 0...12, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }.joined()
        let o = ops(a, b)
        if TextDiff.apply(o, to: a) != b || !o.allSatisfy({ ($0.backspace ?? 0) <= 512 && ($0.insert?.utf16.count ?? 0) <= 512 }) { okRandom = false; break }
    }
    check(okRandom, "text diff: 500 random pairs round-trip (apply(diff(a, b), a) == b)")
    // JSON：只送有值的欄位；status.keyboard 解碼（windowReady 是數字也要能解）
    let enc = String(data: try! JSONEncoder().encode(TextOp(insert: "x")), encoding: .utf8)!
    check(enc == "{\"insert\":\"x\"}", "TextOp encodes only the fields that are set")
    let json = Data(#"{"ok":true,"windowReady":1,"width":1280,"height":720,"keyboard":{"active":true,"text":"hi","secure":true,"keyboardType":7,"returnKeyType":9}}"#.utf8)
    let st = try! JSONDecoder().decode(HostStatus.self, from: json)
    check(st.windowReady == true && st.keyboard == KeyboardState(active: true, text: "hi", secure: true, keyboardType: 7, returnKeyType: 9), "HostStatus decodes status.keyboard")
    let old = try! JSONDecoder().decode(HostStatus.self, from: Data(#"{"windowReady":1,"width":1,"height":1}"#.utf8))
    check(old.keyboard == nil, "an older host without keyboard decodes to nil")
}

// MARK: - 2. codec round trip with real VideoToolbox output

final class RealEncoder {
    var packets: [Data] = []   // FrameTap-format packets (length-prefixed)
    private var session: VTCompressionSession?
    private let codec: VideoCodec
    private var annexParams = Data()
    private let width: Int, height: Int

    init(codec: VideoCodec, width: Int = 640, height: Int = 360) {
        self.codec = codec
        self.width = width; self.height = height
        let type: CMVideoCodecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type, encoderSpecification: nil, imageBufferAttributes: nil,
                                   compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard let session else { fatalError("no encoder") }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 10 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
    }

    func run(frames: Int) {
        guard let session else { return }
        let colours: [(UInt8, UInt8, UInt8)] = [(255, 0, 0), (0, 255, 0), (0, 0, 255)]
        for i in 0..<frames {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            guard let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let c = colours[(i / 5) % 3]
            for px in 0..<(width * height) { base[px * 4] = c.2; base[px * 4 + 1] = c.1; base[px * 4 + 2] = c.0; base[px * 4 + 3] = 255 }
            CVPixelBufferUnlockBaseAddress(pb, [])
            VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: Int64(i) * 16667, timescale: 1_000_000),
                                            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [self] status, _, sb in
                guard status == noErr, let sb else { return }
                emit(sb, pts: UInt64(i) * 16667)
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    private func emit(_ sb: CMSampleBuffer, pts: UInt64) {
        var key = true
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false), CFArrayGetCount(att) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFDictionary.self) as NSDictionary
            key = !((d[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        }
        guard let fd = CMSampleBufferGetFormatDescription(sb), let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        let total = CMBlockBufferGetDataLength(bb)
        var raw = Data(count: total)
        raw.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: total, destination: $0.baseAddress!) }
        // AVCC -> Annex-B（FrameTap.m 的 ftOutput 做的事）
        var annex = Data(), off = 0
        while off + 4 <= total {
            let n = Int(raw[off]) << 24 | Int(raw[off + 1]) << 16 | Int(raw[off + 2]) << 8 | Int(raw[off + 3])
            off += 4
            if n == 0 || off + n > total { break }
            annex.append(contentsOf: [0, 0, 0, 1]); annex.append(raw[off..<(off + n)])
            off += n
        }
        if key {
            var params = Data([codec.rawValue])
            var count = 0
            var ptr: UnsafePointer<UInt8>?; var size = 0
            if codec == .hevc { CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) }
            else { CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) }
            for i in 0..<count {
                if codec == .hevc { CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
                else { CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
                params.append(contentsOf: [0, 0, 0, 1]); params.append(ptr!, count: size)
            }
            annexParams = params
            packets.append(packetBytes(type: 0, pts: pts, payload: params))
        }
        packets.append(packetBytes(type: key ? 1 : 2, pts: pts, payload: annex))
    }

    var config: Data { annexParams }
}

func codecTests() -> [String: Data] {
    var configs: [String: Data] = [:]
    for codec in [VideoCodec.h264, .hevc] {
        print("== codec round trip: \(codec.name) (VideoToolbox encode -> FrameTap packets -> parser -> assembler -> decode) ==")
        let enc = RealEncoder(codec: codec)
        enc.run(frames: 40)
        configs[codec.name] = enc.config
        let wire = enc.packets.reduce(Data(), +)
        // 以不規則大小切塊，模擬 TCP
        var parser = PacketParser()
        let assembler = VideoAssembler()
        let decoder = FrameDecoder()
        var samples = 0, formats = 0, keyReq = 0, nalTypes = Set<Int>()
        assembler.onSample = { sb in samples += 1; decoder.decode(sb) }
        assembler.onFormat = { _ in formats += 1 }
        assembler.onNeedKeyframe = { keyReq += 1 }
        var offset = 0, chunk = 1
        var packetCount = 0
        while offset < wire.count {
            let end = min(wire.count, offset + chunk)
            for p in try! parser.feed(wire[offset..<end]) {
                packetCount += 1
                if p.kind == .key || p.kind == .delta {
                    for n in H264.splitAnnexB(p.payload) { nalTypes.insert(codec == .hevc ? H264.hevcNalType(n) : H264.nalType(n)) }
                }
                assembler.handle(p)
            }
            offset = end
            chunk = chunk % 1700 + 37
        }
        decoder.finish()
        let frames = decoder.snapshot
        let cols = sawColours(frames)
        check(packetCount == enc.packets.count && parser.pendingBytes == 0, "\(codec.name): all \(packetCount) packets parsed from irregular chunks")
        check(formats >= 1 && VideoConfig.parse(enc.config)?.codec == codec, "\(codec.name): config gives a CMVideoFormatDescription (codec id byte \(codec.rawValue))")
        check(samples == 40 && keyReq == 0, "\(codec.name): 40 samples enqueued, no keyframe request (got \(samples))")
        check(frames.count == 40 && frames.allSatisfy { $0.w == 640 }, "\(codec.name): decoder produced \(frames.count) frames of width 640")
        check(cols.r && cols.g && cols.b, "\(codec.name): red, green, blue decode with correct channels")
        if codec == .hevc { check((nalTypes.contains(19) || nalTypes.contains(20)) && nalTypes.contains(1), "hevc: IDR + slice NAL types \(nalTypes.sorted())") }
        else { check(nalTypes.contains(5) && nalTypes.contains(1), "h264: IDR(5) + slice(1) NAL types \(nalTypes.sorted())") }

        // delta before first key is dropped (late joiner), config change forces a new key
        let late = VideoAssembler()
        var lateSamples = 0
        late.onSample = { _ in lateSamples += 1 }
        var lp = PacketParser()
        let idxFirstDelta = enc.packets.firstIndex { $0[4] == 2 }!
        late.handle(try! lp.feed(enc.packets[0]).first!)    // config
        for pk in enc.packets[idxFirstDelta..<(idxFirstDelta + 2)] { late.handle(try! lp.feed(pk).first!) }
        check(lateSamples == 0, "\(codec.name): delta frames before the first keyframe are dropped")
        let notReady = VideoAssembler()
        var asked = 0
        notReady.onNeedKeyframe = { asked += 1 }
        notReady.isReady = { false }
        var np = PacketParser()
        for pk in enc.packets.prefix(4) { for p in try! np.feed(pk) { notReady.handle(p) } }
        check(asked >= 1, "\(codec.name): display not ready -> delta dropped and keyframe requested")
    }
    // 解析度 / 長寬比在串流途中改變（自適應畫面）：新的 config + 關鍵幀 -> 新的格式描述，之後的樣本都是新尺寸
    for codec in [VideoCodec.h264, .hevc] {
        let wide = RealEncoder(codec: codec, width: 640, height: 272), tall = RealEncoder(codec: codec, width: 360, height: 640)
        wide.run(frames: 12); tall.run(frames: 12)
        var parser = PacketParser()
        let assembler = VideoAssembler()
        var formats: [(Int32, Int32)] = [], sampleDims: [(Int32, Int32)] = [], keyReq = 0
        assembler.onFormat = { let d = CMVideoFormatDescriptionGetDimensions($0); formats.append((d.width, d.height)) }
        assembler.onSample = { sb in let d = CMVideoFormatDescriptionGetDimensions(CMSampleBufferGetFormatDescription(sb)!); sampleDims.append((d.width, d.height)) }
        assembler.onNeedKeyframe = { keyReq += 1 }
        for pk in wide.packets + tall.packets { for p in try! parser.feed(pk) { assembler.handle(p) } }
        check(formats.count == 2 && formats[0] == (640, 272) && formats[1] == (360, 640), "\(codec.name): resolution change -> onFormat reports 640x272 then 360x640 (\(formats))")
        check(sampleDims.count == 24 && keyReq == 0 && sampleDims.prefix(12).allSatisfy { $0 == (640, 272) } && sampleDims.suffix(12).allSatisfy { $0 == (360, 640) }, "\(codec.name): all 24 samples enqueued, 12 per size, in order, no keyframe request")
        let rect = ContentRect.fit(aspect: 360.0 / 640.0, in: CGRect(x: 0, y: 0, width: 2622, height: 1206))
        check(abs(rect.width / rect.height - 360.0 / 640.0) < 1e-9 && ContentRect.normalize(CGPoint(x: rect.midX, y: rect.midY), in: rect) == (0.5, 0.5), "\(codec.name): touch mapping follows the new content rect")
    }
    // 舊格式（沒有 codec byte）的 H.264 config 仍可解析
    if let h = configs["h264"] {
        let legacy = Data(h.dropFirst())
        check(H264.formatDescription(fromConfig: legacy)?.0 == .h264, "legacy H.264 config without codec byte still parses")
    }
    return configs
}

// MARK: - 3. live (host.py + real FrameTap)

@MainActor
func liveFull(_ urlText: String) async {
    print("== live full: \(urlText) ==")
    guard let link = Link.parse(urlText) else { check(false, "link parses"); return }
    let pins = MemoryPinStore()
    let api = PlayTouchAPI(link: link, pins: pins)

    // 沒有 pin → 第一次連線記住；之後相同
    let s = try? await api.settings()
    check(s?.inject == "full", "GET /settings over self-signed HTTPS says inject=full")
    let pin = pins.pin(for: link.endpoint)
    check(pin?.count == 64, "TOFU: certificate SHA-256 fingerprint remembered on first connect")
    let again = try? await api.settings()
    check(again != nil && pins.pin(for: link.endpoint) == pin, "second connection accepted with the pinned fingerprint")

    // 錯的指紋 → 拒絕
    let wrong = MemoryPinStore(); wrong.pins[link.endpoint] = String(repeating: "ab", count: 32)
    let api2 = PlayTouchAPI(link: link, pins: wrong)
    do { _ = try await api2.settings(); check(false, "wrong pin must fail") } catch { check((error as? APIError) == nil ? false : { if case .pinMismatch = error as! APIError { return true }; return false }(), "wrong pinned fingerprint is refused (pinMismatch)") }
    api2.invalidate()
    // 錯的 token → unauthorized
    var badLink = link; badLink.token = String(repeating: "f", count: 64)
    let api3 = PlayTouchAPI(link: badLink, pins: pins)
    do { _ = try await api3.settings(); check(false, "wrong token must fail") } catch { check({ if case .unauthorized = error as! APIError { return true }; return false }(), "wrong token -> unauthorized") }
    api3.invalidate()

    // PlaySession：模式偵測、串流、解碼、觸控
    let session = PlaySession(link: link, pins: pins)
    let decoder = FrameDecoder()
    let box = LiveBox()
    session.onSample = { sb in box.lock.lock(); box.samples += 1; box.lock.unlock(); decoder.decode(sb) }
    session.onMode = { box.mode = $0 == .full ? "full" : "minimal" }
    session.onAspect = { box.aspect = $0 }
    session.onFatal = { box.fatal = $0 }
    session.onStatus = { box.status = $0 }
    session.onKeyboard = { k in box.lock.lock(); box.keyboard = k; if box.keyboardSeen.last != k { box.keyboardSeen.append(k) }; box.lock.unlock() }
    session.setViewport(Viewport.pixels(size: CGSize(width: 874, height: 402), scale: 3))   // set before connecting: sent once connected
    session.debugLevel = 2   // ping / Mac stats / upload loops run
    session.start()
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    check(box.mode == "full" && box.fatal == nil, "PlaySession detects full mode (status: \(box.status))")
    check(session.summary().contains("Mac 1280×720") && session.summary().contains("stream 960×540"), "overlay summary shows the host's window and stream size: \(session.summary().replacingOccurrences(of: "\n", with: " | "))")
    check(box.samples > 60, "PlaySession received \(box.samples) video samples in ~3 s")
    check(abs(box.aspect - 16.0 / 9.0) < 0.02, "aspect from the stream format description (\(box.aspect))")
    let h264frames = decoder.snapshot
    let c1 = sawColours(h264frames)
    check(c1.r && c1.g && c1.b, "live H.264 frames decode to red/green/blue (\(h264frames.count) frames)")

    // 除錯資訊：真的 FrameTap（frametap_server）+ 真的 host.py；手機、host、遊戲在同一台機器，共用同一條單調時鐘，所以延遲估計應該是真值
    let d = session.debugSnapshot()
    print("      debug snapshot: \(d.transport) \(d.codec) \(d.stream.map { "\($0.w)x\($0.h)" } ?? "?") rx \(d.rxFps) fps \(d.kbps) kbps keys \(d.keyframes) late \(d.late) rtt \(d.rttMs.median ?? -1) ms (best \(d.rttMs.best ?? -1)) touch n=\(d.touchMs.n) latency median \(d.latencyMs.median ?? -1) p95 \(d.latencyMs.p95 ?? -1) ms ±\(d.latencyMs.errorMs ?? -1) (n=\(d.latencyMs.n))")
    check(d.transport == "HTTPS chunked /stream" && d.codec == "h264" && d.stream?.w == 960, "debug: transport, codec and stream size (\(d.transport), \(d.codec), \(d.stream.map { "\($0.w)x\($0.h)" } ?? "?"))")
    check(d.rxFps > 20 && d.kbps > 0 && d.keyframes >= 1, "debug: received fps \(d.rxFps), \(d.kbps) kbps, \(d.keyframes) keyframes")
    check(d.rttMs.n >= 3 && (d.rttMs.median ?? 999) < 100, "debug: network RTT from /ping, median \(d.rttMs.median ?? -1) ms over \(d.rttMs.n) pings")
    check(d.latencyMs.n > 20 && (d.latencyMs.median ?? -1) >= 0 && (d.latencyMs.median ?? 999) < 500, "debug: capture->display latency estimate median \(d.latencyMs.median ?? -1) ms, p95 \(d.latencyMs.p95 ?? -1) ms (n=\(d.latencyMs.n))")
    check((session.macStats?.encoderMs?.n ?? 0) > 0 && (session.macStats?.encoderMs?.avg ?? 999) < 100, "debug: Mac encoder stats via /stats: encode avg \(session.macStats?.encoderMs?.avg ?? -1) ms, p95 \(session.macStats?.encoderMs?.p95 ?? -1), capture->send avg \(session.macStats?.captureToSendMs?.avg ?? -1) ms, \(session.macStats?.encoderFps ?? -1) fps")

    // 觸控：三指，down / move(合併) / up，之後檢查 host 收到的順序
    session.touch(.init(id: 0, phase: "down", x: 0.1, y: 0.2)); session.touch(.init(id: 3, phase: "down", x: 0.9, y: 0.8))
    session.flushTouches()
    try? await Task.sleep(nanoseconds: 300_000_000)
    for i in 1...5 { session.touch(.init(id: 0, phase: "move", x: 0.1 + Double(i) * 0.01, y: 0.2)) }
    session.flushTouches()
    try? await Task.sleep(nanoseconds: 300_000_000)
    session.touch(.init(id: 0, phase: "up", x: 0.15, y: 0.2)); session.touch(.init(id: 3, phase: "cancel", x: 0.9, y: 0.8))
    session.flushTouches()
    try? await Task.sleep(nanoseconds: 1_200_000_000)   // 也讓 keepalive/status 輪詢跑過
    check(session.fingerCount == 0, "no fingers left after up/cancel")

    // 遠端鍵盤：host 的假遊戲文字框一開始就取得焦點、內容 "hi"
    check(box.keyboard.active && box.keyboard.text == "hi" && box.keyboard.returnKeyType == 9, "PlaySession reports status.keyboard (active, text hi, return key done)")
    session.sendText(TextDiff.ops(from: "hi", to: "hey"))
    try? await Task.sleep(nanoseconds: 1_800_000_000)
    check(box.keyboard.active && box.keyboard.text == "hey" && !session.hasPendingText, "typing e,y: ops reached the host in order, field now says hey")
    session.sendText([TextOp(submit: true)])
    try? await Task.sleep(nanoseconds: 1_800_000_000)
    check(!box.keyboard.active, "submit closed the fake field -> keyboard inactive")
    session.sendText([TextOp(insert: "late")])   // 沒有文字框了：host 回 400，只會顯示在狀態列，不能弄壞連線
    try? await Task.sleep(nanoseconds: 1_200_000_000)
    check(session.connected && box.fatal == nil, "a text op with no focused field is a soft error, the session stays connected")

    // 自適應畫面：旋轉 / 大小改變時連續回報，250 ms 內合併成最後一個（host 只會收到 2622x1206 和最後的 1170x540）
    session.setViewport(Viewport.pixels(size: CGSize(width: 600, height: 300), scale: 2))
    session.setViewport(Viewport.pixels(size: CGSize(width: 585, height: 270), scale: 2))
    try? await Task.sleep(nanoseconds: 1_600_000_000)

    // codec 切換：POST /settings → 新 config + 關鍵幀
    let before = box.samples
    var st = (try? await session.refreshSettings())!
    check(st.codec == "h264", "settings report codec h264 by default")
    st.codec = "hevc"
    do { try await session.apply(st); check(session.settings?.codec == "hevc", "POST /settings codec=hevc accepted") } catch { check(false, "apply hevc: \(error)") }
    try? await Task.sleep(nanoseconds: 2_500_000_000)
    check(box.samples > before + 40, "video keeps flowing after switching to HEVC (\(box.samples - before) more samples)")
    let allFrames = decoder.snapshot
    let c2 = sawColours(Array(allFrames.dropFirst(h264frames.count + 5)))
    check(c2.r && c2.g && c2.b, "frames after the switch (HEVC) decode to red/green/blue")
    st.codec = "h264"
    try? await session.apply(st)
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    let b2 = box.samples
    try? await Task.sleep(nanoseconds: 700_000_000)
    check(box.samples > b2 + 20, "video flows after switching back to H.264")
    do { var badSt = st; badSt.codec = "av1"; try await session.apply(badSt); check(false, "av1 must be rejected") } catch { check(true, "codec av1 rejected by the host") }

    // 背景：pause 會放開並停串流
    await session.pause()
    let b3 = box.samples
    try? await Task.sleep(nanoseconds: 800_000_000)
    check(box.samples <= b3 + 2, "stream stops after pause()")
    await session.shutdown()
    decoder.finish()
}

final class LiveBox: @unchecked Sendable {
    let lock = NSLock()
    var samples = 0
    var mode = ""
    var aspect = 0.0
    var fatal: String?
    var status = ""
    var images = 0
    var keyboard = KeyboardState.inactive
    var keyboardSeen: [KeyboardState] = []
}

@MainActor
func liveMinimal(_ urlText: String) async {
    print("== live minimal: \(urlText) ==")
    guard let link = Link.parse(urlText) else { check(false, "link parses"); return }
    let session = PlaySession(link: link, pins: MemoryPinStore())
    let box = LiveBox()
    session.onMode = { box.mode = $0 == .full ? "full" : "minimal" }
    session.onImage = { img in box.images += 1; box.aspect = Double(img.width) / Double(img.height) }
    session.onFatal = { box.fatal = $0 }
    session.start()
    try? await Task.sleep(nanoseconds: 2_500_000_000)
    check(box.mode == "minimal" && box.fatal == nil, "PlaySession detects minimal mode over plain HTTP")
    check(box.images >= 2, "JPEG long-poll delivered \(box.images) distinct frames")
    check(abs(box.aspect - 16.0 / 9.0) < 0.02, "aspect from JPEG size (\(box.aspect))")
    session.touch(.init(id: 1, phase: "down", x: 0.5, y: 0.5)); session.touch(.init(id: 1, phase: "up", x: 0.5, y: 0.5))
    session.flushTouches()
    try? await Task.sleep(nanoseconds: 600_000_000)
    await session.shutdown()
}

// MARK: - daemon (library) client

/// Core/Daemon.swift：配對連結、清單 / session 解碼、選項的儲存。不需要網路。
func daemonTests() {
    print("== daemon ==")
    let secret = "0123456789abcdef0123456789abcdef"
    // PairLink
    let p = PairLink.parse("  https://192.168.1.5:19469/#pair=\(secret) \n")
    check(p == PairLink(host: "192.168.1.5", port: 19469, secret: secret), "PairLink.parse with fragment secret")
    check(PairLink.parse("https://10.0.0.2/#pair=\(secret)")?.port == 19469, "default pairing port 19469")
    check(PairLink.parse("https://10.0.0.2:19469/#\(secret)") == nil && PairLink.parse("http://10.0.0.2:19469/#pair=\(secret)") == nil
          && PairLink.parse("https://10.0.0.2:19469/#pair=short") == nil && PairLink.parse("https://10.0.0.2:19469/") == nil && PairLink.parse("junk") == nil,
          "PairLink rejects a bare token, http, short secret, no fragment, junk")
    check(Link.parse("https://192.168.1.5:19469/#pair=\(secret)") == nil && PairLink.parse("https://192.168.1.5:19470/#\(secret)") == nil,
          "host.py links and pairing links never parse as each other")
    check(p?.baseURL.absoluteString == "https://192.168.1.5:19469" && p?.endpoint == "192.168.1.5:19469", "PairLink baseURL / endpoint")
    let stored = try! JSONEncoder().encode(p!)                       // what the Keychain item holds
    check(try! JSONDecoder().decode(PairLink.self, from: stored) == p, "PairLink survives the Keychain JSON round trip")
    check(p?.resolve("/icon/com.a.b")?.absoluteString == "https://192.168.1.5:19469/icon/com.a.b"
          && p?.resolve("https://evil.example/icon/x") == nil && p?.resolve("http://192.168.1.5:19469/icon/x") == nil && p?.resolve("https://192.168.1.5:1/icon/x") == nil,
          "icon URLs resolve against the daemon only")

    // GameInfo
    let list = Data(#"[{"bundleId":"com.a.b","name":"Alpha","version":"1.0","iconURL":"/icon/com.a.b"},{"bundleId":"com.c.d","name":"","extra":1}]"#.utf8)
    let games = try! JSONDecoder().decode([GameInfo].self, from: list)
    check(games.count == 2 && games[0] == GameInfo(bundleId: "com.a.b", name: "Alpha", version: "1.0", iconURL: "/icon/com.a.b") && games[0].id == "com.a.b", "GameInfo decodes the /games shape")
    check(games[1].name == "com.c.d" && games[1].version == "" && games[1].iconURL == nil, "missing / empty fields fall back (name = bundle id)")
    check((try? JSONDecoder().decode([GameInfo].self, from: Data(#"[{"name":"x"}]"#.utf8))) == nil, "an entry without bundleId is an error")

    // GameSession
    let off = try! JSONDecoder().decode(GameSession.self, from: Data(#"{"running":false,"starting":false}"#.utf8))
    check(off == GameSession.none && off.link == nil, "GameSession: not running")
    let tok = String(repeating: "ab", count: 32)
    let on = try! JSONDecoder().decode(GameSession.self, from: Data(#"{"running":true,"starting":false,"bundleId":"com.a.b","name":"Alpha","url":"https://192.168.1.5:19470/#\#(tok)","token":"\#(tok)","inject":"full","headless":true,"codec":"hevc","adopted":false,"reused":true}"#.utf8))
    check(on.running && on.bundleId == "com.a.b" && on.inject == "full" && on.headless == true && on.codec == "hevc" && on.reused == true, "GameSession: running fields")
    check(on.link == Link(scheme: "https", host: "192.168.1.5", port: 19470, token: tok), "GameSession.link = the host.py Link")
    let odd = try! JSONDecoder().decode(GameSession.self, from: Data(#"{"running":true,"url":"not a url","headless":null}"#.utf8))
    check(odd.running && odd.link == nil && odd.headless == nil, "bad url / null headless do not break decoding")

    // StartOptions + per-game memory
    let o = StartOptions(inject: "full", headless: false, codec: "hevc")
    let json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(o)) as! [String: Any]
    check(Set(json.keys) == ["inject", "headless", "codec", "fps"] && json["inject"] as? String == "full" && json["headless"] as? Bool == false, "StartOptions JSON keys match daemon.py's /start")
    check(StartOptions(inject: "weird", headless: true, codec: "av1").normalized() == .standard, "unknown inject / codec fall back to the defaults")
    let suite = "playtouch.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = GameOptionsStore(defaults: defaults)
    check(store.options(for: "com.a.b") == .standard, "no saved options -> defaults")
    store.save(o, for: "com.a.b")
    store.save(StartOptions(inject: "minimal", headless: true, codec: "h264"), for: "com.c.d")
    check(GameOptionsStore(defaults: defaults).options(for: "com.a.b") == o && store.options(for: "com.c.d").inject == "minimal", "options are remembered per game (also by a new store instance)")
    defaults.set(Data("garbage".utf8), forKey: "gameOptions.v1")
    check(store.options(for: "com.a.b") == .standard, "corrupt stored options -> defaults")
}

/// daemon.py（tests/daemon_test.py 起的，假 PlayCover 資料夾 + 假 host）上的 DaemonAPI：整條 啟動 / 結束 流程。
@MainActor
func liveDaemon(_ urlText: String) async {
    print("== live daemon: \(urlText) ==")
    guard let pair = PairLink.parse(urlText) else { check(false, "pair link parses"); return }
    let pins = MemoryPinStore()
    let api = DaemonAPI(pair: pair, pins: pins)
    let games = try? await api.games()
    check(games?.map(\.bundleId) == ["com.example.fake", "com.example.other"] && games?.first?.name == "Fake Game", "GET /games over self-signed HTTPS")
    check(pins.pin(for: pair.endpoint)?.count == 64, "TOFU: daemon certificate fingerprint remembered")
    if let game = games?.first, let data = try? await api.icon(game) {
        check(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), "icon is a PNG")
    } else { check(false, "icon download") }
    let idle = try? await api.currentSession()
    check(idle == GameSession.none, "no session at first")
    if let game = games?.first {
        let started = try? await api.start(game, options: StartOptions(inject: "minimal", headless: true, codec: "h264"))
        check(started?.running == true && started?.bundleId == game.bundleId && started?.link?.scheme == "http" && started?.link?.token.count == 64, "start returns a session with a usable Link")
        let current = try? await api.currentSession()
        check(current?.token == started?.token, "GET /session sees it")
        let reused = try? await api.start(game, options: StartOptions(inject: "minimal", headless: false, codec: "hevc"))
        check(reused?.reused == true && reused?.token == started?.token, "start again with the same video mode reuses the session")
        do { try await api.stop() } catch { check(false, "stop: \(error)") }
        let after = try? await api.currentSession()
        check(after?.running == false, "stop ends the session")
        do { _ = try await api.start(GameInfo(bundleId: "com.nope", name: "x"), options: .standard); check(false, "unknown game must fail") }
        catch { check({ if case .http(404, _) = error as! APIError { return true }; return false }(), "unknown game -> http 404") }
    }
    let wrong = DaemonAPI(pair: PairLink(host: pair.host, port: pair.port, secret: String(repeating: "e", count: 64)), pins: pins)
    do { _ = try await wrong.games(); check(false, "wrong secret must fail") }
    catch { check({ if case .pairRejected = error as! APIError { return true }; return false }(), "wrong pairing secret -> pairRejected") }
    wrong.invalidate()
    let badPin = MemoryPinStore(); badPin.pins[pair.endpoint] = String(repeating: "ab", count: 32)
    let pinned = DaemonAPI(pair: pair, pins: badPin)
    do { _ = try await pinned.games(); check(false, "wrong pin must fail") }
    catch { check({ if case .pinMismatch = error as! APIError { return true }; return false }(), "wrong pinned certificate -> pinMismatch") }
    pinned.invalidate()
    api.invalidate()
}

// MARK: - gamepad

func padTests() {
    var s = PadState()
    s.set(.a, true); s.set(.right, true); s.lt = 0.4; s.lx = -1.5; s.ry = 0.002
    let n = s.normalized()
    check(n.buttons == (1 << 0 | 1 << 14) && n.lx == -1 && n.ry == 0 && n.lt == 0.4, "PadState.normalized clamps axes, drops stick noise, keeps buttons")
    var gate = PadGate()
    check(gate.due(n, now: 0), "first state is due")
    gate.sent(n, now: 0)
    check(!gate.due(n, now: 0.5) && gate.due(n, now: 1.0), "unchanged state waits for the 1 s keepalive")
    var m = n; m.set(.b, true)
    check(gate.due(m, now: 0.1), "a changed state is due at once")
    check(!gate.due(nil, now: 5) == false, "after a connect, nil (unplugged) is due")
    gate.sent(nil, now: 5)
    check(!gate.due(nil, now: 9), "nothing to send when there never was or no longer is a pad")
    let json = String(data: try! JSONEncoder().encode(PadWire(n, name: "Test Pad")), encoding: .utf8)!
    check(json.contains("\"c\":1") && json.contains("\"b\":16385") && json.contains("\"nm\":\"Test Pad\"") && !json.contains("rx\":null"), "PadWire encodes compact keys")
    check(String(data: try! JSONEncoder().encode(PadWire.disconnect), encoding: .utf8) == "{\"c\":0}", "PadWire.disconnect is {c:0}")
    let status = try? JSONDecoder().decode(HostStatus.self, from: Data(#"{"windowReady":1,"pads":1,"hapTotal":3,"haptics":[{"kind":"impact","intensity":0.6,"durationMs":30}]}"#.utf8))
    check(status?.haptics == [HapticEvent(kind: "impact", intensity: 0.6, durationMs: 30)] && status?.pads == 1, "HostStatus decodes haptics and pads")
}

// MARK: - 遊戲聲音：封包 -> AudioConfig / 幀 -> AAC-ELD 解碼（真的 Core Audio）

/// build/audio selftest 的輸出（config + 1 秒 440 Hz 正弦的 AAC-ELD 封包）-> PacketParser -> AACDecoder，檢查頻率和音量。
func audioDecodeTests(_ path: String) {
    print("== audio decode: \(path) ==")
    guard let data = FileManager.default.contents(atPath: path) else { check(false, "audio selftest file readable"); return }
    var parser = PacketParser()
    guard let packets = try? parser.feed(data) else { check(false, "audio packets parse"); return }
    guard let first = packets.first, first.type == 0, let config = AudioConfig.parse(first.payload) else { check(false, "first packet is a valid audio config"); return }
    check(config.sampleRate == 48000 && config.channels == 2 && config.frameSamples >= 256, "config: 48 kHz stereo, \(config.codec) \(config.frameSamples) samples/frame")
    guard let decoder = AACDecoder(config) else { check(false, "decoder created for \(config.codec)"); return }
    var pcm: [Float] = []
    var ptsOK = true, last: UInt64 = 0
    for packet in packets.dropFirst() where packet.type == 1 {
        if last != 0 && packet.pts <= last { ptsOK = false }
        last = packet.pts
        for frame in AudioConfig.frames(in: packet.payload) { if let out = decoder.decode(frame) { pcm += out } }
    }
    check(ptsOK, "audio packet pts strictly increase")
    check(pcm.count >= 2 * 40_000, "decoded about a second of audio (\(pcm.count / 2) frames)")
    // 跳過編碼器的啟動延遲，量中間 0.5 秒：RMS 約 0.5/sqrt(2) = 0.35，過零率約 440 Hz
    let body = Array(pcm[(2 * 12_000)..<min(pcm.count, 2 * 36_000)])
    let left = stride(from: 0, to: body.count, by: 2).map { body[$0] }
    let rms = (left.reduce(0) { $0 + Double($1 * $1) } / Double(left.count)).squareRoot()
    var crossings = 0
    for i in 1..<left.count where left[i - 1] < 0 && left[i] >= 0 { crossings += 1 }
    let hz = Double(crossings) / (Double(left.count) / 48000)
    check(abs(rms - 0.3536) < 0.04, "decoded level matches the sine (rms \(String(format: "%.3f", rms)))")
    check(abs(hz - 440) < 12, "decoded frequency is 440 Hz (\(Int(hz)) Hz)")
    check(AudioConfig.frames(in: Data([2, 0, 3, 1, 2, 3, 0, 5, 9])).count == 1, "frames(in:) stops at a truncated frame")
    check(AudioConfig.parse(Data("{}".utf8)) == nil, "bad config rejected")
}

// MARK: - 自適應畫質：和 index.html 的 AUTOQ 區塊共用 ios/tests/adaptive_vectors.json

func autoQualityTests() {
    struct Step: Decodable { var n: Int; var sample: [String: Double] }
    struct Case: Decodable { var name: String; var start: Int; var max: Int?; var native: Int?; var steps: [Step]; var changes: [[Int]]; var final: [Int]; var reason: String }
    struct V: Decodable { var cases: [Case] }
    guard let data = FileManager.default.contents(atPath: "ios/tests/adaptive_vectors.json"), let v = try? JSONDecoder().decode(V.self, from: data) else {
        check(false, "adaptive_vectors.json readable (run from the repo root)"); return
    }
    for c in v.cases {
        var q = AutoQuality(startBitrate: c.start, maxBitrate: c.max ?? 50, nativeWidth: c.native ?? 0)
        var changes: [[Int]] = []
        var t = 0.0
        for step in c.steps {
            for _ in 0..<step.n {
                let d = step.sample
                let s = HealthSample(rttMs: d["rttMs"], rttBestMs: d["rttBestMs"], rxKbps: Int(d["rxKbps"] ?? 0), targetKbps: Int(d["targetKbps"] ?? 0),
                                     rxFps: d["rxFps"] ?? 60, targetFps: Int(d["targetFps"] ?? 60), lateDelta: Int(d["lateDelta"] ?? 0), latencyMs: d["latencyMs"])
                if q.update(s, now: t) { changes.append([Int(t), q.bitrate, q.width]) }
                t += 1
            }
        }
        check(changes == c.changes, "auto quality: \(c.name)")
        check([q.bitrate, q.width] == c.final && q.reason.contains(c.reason), "auto quality: \(c.name) ends at \(q.summary(pixels: 2556))")
    }
    var q = AutoQuality(startBitrate: 25, nativeWidth: 2556)
    check(q.summary(pixels: 2556) == "auto: 25 Mbps 2556px — start", "auto summary line format")
    q.reset(startBitrate: 20)
    check(q.bitrate == 20 && q.width == 0, "reset re-seeds the controller")
}

// MARK: - main

@main
struct Main {
    static func main() async {
        let args = CommandLine.arguments
        if args.count >= 3 && args[1] == "live-full" {
            await liveFull(args[2])
        } else if args.count >= 3 && args[1] == "live-daemon" {
            await liveDaemon(args[2])
        } else if args.count >= 3 && args[1] == "live-minimal" {
            await liveMinimal(args[2])
        } else if args.count >= 3 && args[1] == "audio-decode" {
            audioDecodeTests(args[2])
        } else if args.count >= 3 && args[1] == "dump-configs" {
            // 把真實的 VideoToolbox config 封包寫成 JSON，給 node 驗證 index.html 的 hvcC 建構
            unitTests()
            let configs = codecTests()
            let json = try! JSONSerialization.data(withJSONObject: configs.mapValues { Array($0) })
            try! json.write(to: URL(fileURLWithPath: args[2]))
            print("wrote \(args[2])")
        } else {
            unitTests()
            padTests()
            autoQualityTests()
            _ = codecTests()
        }
        print(failures == 0 ? "RESULT: PASS" : "RESULT: FAIL (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }
}
