import Foundation
import AudioToolbox
import AVFoundation
import CoreMedia

// 遊戲聲音（Mac -> iPhone）。host.py 的 GET /audio 送的封包格式和影像一樣：[4B 長度][1B 型別][8B pts][payload]。
//   型別 0 = config：JSON {codec: "aace"|"aac", sampleRate, channels, frameSamples, bitrate, asc, cookie}（asc / cookie 為 base64）
//   型別 1 = 音訊：payload = [1B n]{[2B 大小][AAC 一幀]} × n；pts = 第一幀的擷取時間，微秒，在 Mac 的 CLOCK_UPTIME_RAW 上
//          （和 FrameTap 的 ftNow() 同一條時鐘：影像擷取時間 = ptsBaseUs + 影像 pts，音訊擷取時間 = pts）
//   型別 3 = keepalive（忽略）

struct AudioConfig: Equatable {
    var codec: String        // "aace"（AAC-ELD）| "aac"（AAC-LC，Mac 沒有 ELD 編碼器時的備案）
    var sampleRate: Double
    var channels: Int
    var frameSamples: Int
    var cookie: Data         // Core Audio 的 magic cookie（ES descriptor），解碼器直接吃

    static func parse(_ payload: Data) -> AudioConfig? {
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let codec = json["codec"] as? String, codec == "aace" || codec == "aac",
              let rate = json["sampleRate"] as? Double, rate == 48000,
              let channels = json["channels"] as? Int, channels == 2,
              let frames = json["frameSamples"] as? Int, (256...2048).contains(frames),
              let cookieText = json["cookie"] as? String, let cookie = Data(base64Encoded: cookieText) else { return nil }
        return AudioConfig(codec: codec, sampleRate: rate, channels: channels, frameSamples: frames, cookie: cookie)
    }

    /// 型別 1 的 payload 拆成一幀一幀
    static func frames(in payload: Data) -> [Data] {
        let b = [UInt8](payload)
        guard let count = b.first else { return [] }
        var out: [Data] = [], i = 1
        for _ in 0..<Int(count) {
            guard i + 2 <= b.count else { break }
            let size = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
            guard size > 0, i + size <= b.count else { break }
            out.append(Data(b[i..<(i + size)])); i += size
        }
        return out
    }
}

/// AAC-ELD / AAC-LC -> Float32 交錯立體聲（AudioConverter）
final class AACDecoder {
    private var converter: AudioConverterRef?
    let frameSamples: Int

    init?(_ config: AudioConfig) {
        frameSamples = config.frameSamples
        var input = AudioStreamBasicDescription(mSampleRate: config.sampleRate, mFormatID: config.codec == "aace" ? kAudioFormatMPEG4AAC_ELD : kAudioFormatMPEG4AAC,
                                                mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(config.frameSamples), mBytesPerFrame: 0,
                                                mChannelsPerFrame: UInt32(config.channels), mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(mSampleRate: config.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
                                                 mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var made: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &made) == noErr, let made else { return nil }
        converter = made
        _ = config.cookie.withUnsafeBytes { AudioConverterSetProperty(made, kAudioConverterDecompressionMagicCookie, UInt32(config.cookie.count), $0.baseAddress!) }
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    /// 解碼器要的輸入在 FillComplexBuffer 期間必須一直有效：用自己配置的記憶體
    private final class Feed {
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 8)
        let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        var size = 0, used = false
        init(_ d: Data) {
            size = min(d.count, 4096)
            d.withUnsafeBytes { bytes.copyMemory(from: $0.baseAddress!, byteCount: size) }
            description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(size))
        }
        deinit { bytes.deallocate(); description.deallocate() }
    }

    /// 一幀壓縮資料 -> frameSamples × 2 個 Float（交錯）；失敗回 nil
    func decode(_ frame: Data) -> [Float]? {
        guard let converter, !frame.isEmpty else { return nil }
        let feed = Feed(frame)
        var out = [Float](repeating: 0, count: frameSamples * 2)
        var packets = UInt32(frameSamples)
        let status: OSStatus = out.withUnsafeMutableBytes { outBytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
            let callback: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, outDesc, userData in
                let feed = Unmanaged<Feed>.fromOpaque(userData!).takeUnretainedValue()
                if feed.used { ioPackets.pointee = 0; return 1 }
                feed.used = true
                ioData.pointee.mNumberBuffers = 1
                ioData.pointee.mBuffers = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(feed.size), mData: feed.bytes)
                ioPackets.pointee = 1
                outDesc?.pointee = feed.description
                return noErr
            }
            return AudioConverterFillComplexBuffer(converter, callback, Unmanaged.passUnretained(feed).toOpaque(), &packets, &list, nil)
        }
        guard status == noErr || status == 1, packets > 0 else { return nil }
        return out
    }
}

/// 抖動緩衝與播放：解碼後的 PCM 交給 AVSampleBufferAudioRenderer，由 AVSampleBufferRenderSynchronizer 按「抵達時間 + 緩衝」排程。
/// 自己的時間軸從 0 開始、按樣本數連續；落後（沒資料了）或領先太多就整條重新對齊。所有方法在串流 queue 上呼叫。
final class AudioPlayer: @unchecked Sendable {
    static let minDelayMs = 40.0, maxDelayMs = 250.0, maxLeadMs = 160.0

    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var decoder: AACDecoder?
    private var format: CMAudioFormatDescription?
    private var timelineFrames: Int64 = 0       // 下一個要排進去的樣本在自己的時間軸上的位置
    private var anchored = false
    private let lock = NSLock()
    private var kbpsBytes: [(t: Double, n: Int)] = []
    private var lastLeadMs = 0.0
    private(set) var dropped = 0, reanchors = 0, decodeErrors = 0

    /// 這一幀應該在抵達之後多久播（毫秒）：UI / session 用時鐘同步和影像延遲算出來，沒有就用 minDelayMs。參數 = 這一批的音訊 pts（微秒，Mac 時鐘）。
    var desiredDelayMs: ((Double) -> Double?)?

    init() {
        synchronizer.addRenderer(renderer)
    }

    var bufferMs: Double { lock.lock(); defer { lock.unlock() }; return lastLeadMs }
    func kbps(at now: Double = nowMicros()) -> Int {
        lock.lock(); defer { lock.unlock() }
        kbpsBytes.removeAll { now - $0.t > 2_000_000 }
        return Int((Double(kbpsBytes.reduce(0) { $0 + $1.n }) * 8 / 1000 / 2).rounded())
    }

    func reset() {
        renderer.flush()
        synchronizer.rate = 0
        decoder = nil; anchored = false; timelineFrames = 0
        lock.lock(); kbpsBytes = []; lastLeadMs = 0; lock.unlock()
    }

    func handle(_ packet: Packet) {
        switch packet.type {
        case 0:
            guard let config = AudioConfig.parse(packet.payload) else { return }
            decoder = AACDecoder(config)
            var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                   mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            format = nil
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
            renderer.flush(); anchored = false
        case 1:
            guard let decoder, let format else { return }
            let frames = AudioConfig.frames(in: packet.payload)
            lock.lock(); kbpsBytes.append((nowMicros(), packet.payload.count + 13)); lock.unlock()
            for frame in frames {
                guard let pcm = decoder.decode(frame) else { decodeErrors += 1; continue }
                enqueue(pcm, format: format, firstPts: Double(packet.pts))
            }
        default: break
        }
    }

    private func enqueue(_ pcm: [Float], format: CMAudioFormatDescription, firstPts: Double) {
        let frames = pcm.count / 2
        let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000)
        var leadMs = 0.0
        if anchored {
            let playing = synchronizer.currentTime().seconds
            leadMs = (Double(timelineFrames) / 48000 - playing) * 1000
            if leadMs < 0 || leadMs > Self.maxLeadMs + 100 { anchored = false }   // 餓死了，或積太多：整條重來
        }
        if !anchored {
            renderer.flush()
            let delay = min(Self.maxDelayMs, max(Self.minDelayMs, desiredDelayMs?(firstPts) ?? Self.minDelayMs))
            timelineFrames = 0
            synchronizer.setRate(1, time: .zero, atHostTime: now + CMTime(seconds: delay / 1000, preferredTimescale: 1_000_000))
            anchored = true; reanchors += 1; leadMs = 0
        } else if leadMs > Self.maxLeadMs {   // 領先太多（網路突然一口氣送來）：丟掉這一幀把緩衝壓回去
            dropped += 1
            return
        }
        guard renderer.isReadyForMoreMediaData, let buffer = Self.sampleBuffer(pcm, format: format, startFrame: timelineFrames) else { dropped += 1; return }
        renderer.enqueue(buffer)
        timelineFrames += Int64(frames)
        lock.lock(); lastLeadMs = max(0, leadMs) + Double(frames) / 48; lock.unlock()
    }

    static func sampleBuffer(_ pcm: [Float], format: CMAudioFormatDescription, startFrame: Int64) -> CMSampleBuffer? {
        let bytes = pcm.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        guard pcm.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }) == noErr else { return nil }
        var sample: CMSampleBuffer?
        let pts = CMTime(value: startFrame, timescale: 48000)
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: pcm.count / 2, presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}

#if os(iOS)
/// AVAudioSession：只播放時用 .playback；開了麥克風改 .playAndRecord（預設走喇叭，戴耳機比較不會回授）
enum AudioSessionConfig {
    @MainActor static func apply(microphone: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if microphone {
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
            } else {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
        } catch {}
    }
    @MainActor static func deactivate() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
}
#endif
