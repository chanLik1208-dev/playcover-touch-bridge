import Foundation
import CoreMedia

enum VideoCodec: UInt8 {
    case h264 = 1
    case hevc = 2
    var name: String { self == .h264 ? "h264" : "hevc" }
}

/// config 封包（type 0）的內容：開頭可有 1 位元組 codec id（1 = H.264、2 = HEVC），其後是 Annex-B 參數集。
/// 舊版沒有前綴（第一個位元組一定是 0x00，即起始碼的開頭）→ 視為 H.264。
struct VideoConfig: Equatable {
    var codec: VideoCodec
    var annexB: Data

    static func parse(_ payload: Data) -> VideoConfig? {
        guard let first = payload.first else { return nil }
        if first == 0 { return VideoConfig(codec: .h264, annexB: payload) }
        guard let codec = VideoCodec(rawValue: first) else { return nil }
        return VideoConfig(codec: codec, annexB: payload.dropFirst().withUnsafeBytes { Data($0) })
    }
}

/// Annex-B 與 AVCC 轉換，邏輯和 index.html 的 splitAnnexB / toAVCC 一致。
enum H264 {
    /// 以 00 00 01 為起始碼切開 NAL；起始碼前若多一個 00（4 位元組起始碼）就一併去掉。
    static func splitAnnexB(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var nals: [Data] = []
        var i = 0
        var start = -1
        while i + 2 < b.count {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                if start >= 0 {
                    var e = i
                    if b[e - 1] == 0 { e -= 1 }
                    nals.append(Data(b[start..<e]))
                }
                start = i + 3
                i += 3
            } else {
                i += 1
            }
        }
        if start >= 0 { nals.append(Data(b[start...])) }
        return nals
    }

    /// Annex-B → AVCC：每個 NAL 前面放 4 位元組大端長度。
    static func toAVCC(_ d: Data) -> Data {
        let nals = splitAnnexB(d)
        var out = Data()
        out.reserveCapacity(nals.reduce(0) { $0 + 4 + $1.count })
        for n in nals {
            var len = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(n)
        }
        return out
    }

    static func nalType(_ n: Data) -> Int { n.isEmpty ? -1 : Int(n[n.startIndex] & 31) }

    /// HEVC 的 NAL 型別在第一個位元組的 bit 1...6
    static func hevcNalType(_ n: Data) -> Int { n.isEmpty ? -1 : Int((n[n.startIndex] >> 1) & 63) }

    /// config 封包 → (SPS, PPS)，找不到任一個就回傳 nil。
    static func parameterSets(fromConfig payload: Data) -> (sps: Data, pps: Data)? {
        let nals = splitAnnexB(payload)
        guard let sps = nals.first(where: { nalType($0) == 7 }), let pps = nals.first(where: { nalType($0) == 8 }) else { return nil }
        return (sps, pps)
    }

    /// HEVC：VPS(32) + SPS(33) + PPS(34)，順序固定
    static func hevcParameterSets(fromConfig payload: Data) -> [Data]? {
        let nals = splitAnnexB(payload)
        guard let vps = nals.first(where: { hevcNalType($0) == 32 }),
              let sps = nals.first(where: { hevcNalType($0) == 33 }),
              let pps = nals.first(where: { hevcNalType($0) == 34 }) else { return nil }
        return [vps, sps, pps]
    }

    /// 編碼端固定標 BT.709 video range；HEVC 這裡明確寫進格式描述，顯示層就和 WebCodecs（index.html 的 colorSpace）一樣解讀。
    /// （H.264 的格式描述由 SPS 的 VUI 決定，VUI 由編碼端寫入同樣的 BT.709。）
    static let bt709Extensions: CFDictionary = [
        kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
        kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
        kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        kCMFormatDescriptionExtension_FullRangeVideo: false,
    ] as CFDictionary

    /// 格式描述上的顏色標記（顯示層就是依這些解讀顏色）；沒標就寫 untagged，不猜。
    static func colourDescription(_ fd: CMVideoFormatDescription) -> String {
        func tag(_ k: CFString) -> String { (CMFormatDescriptionGetExtension(fd, extensionKey: k) as? String) ?? "untagged" }
        let full = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool
        return "\(tag(kCMFormatDescriptionExtension_ColorPrimaries))/\(tag(kCMFormatDescriptionExtension_TransferFunction))/\(tag(kCMFormatDescriptionExtension_YCbCrMatrix)) " + (full == nil ? "range untagged" : full! ? "full" : "limited")
    }

    static func formatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        formatDescription(codec: .h264, parameterSets: [sps, pps])
    }

    static func formatDescription(codec: VideoCodec, parameterSets sets: [Data]) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let arrays = sets.map { [UInt8]($0) }
        // 指標只在 closure 內有效，所以用遞迴把每個陣列的指標都固定住
        func build(_ index: Int, _ pointers: [UnsafePointer<UInt8>]) -> OSStatus {
            if index == arrays.count {
                let sizes = arrays.map { $0.count }
                if codec == .h264 {
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                        parameterSetPointers: pointers, parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
                }
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: bt709Extensions, formatDescriptionOut: &desc)
            }
            return arrays[index].withUnsafeBufferPointer { b in build(index + 1, pointers + [b.baseAddress!]) }
        }
        return build(0, []) == noErr ? desc : nil
    }

    /// 由 config 封包建立格式描述（H.264 或 HEVC）
    static func formatDescription(fromConfig payload: Data) -> (VideoCodec, CMVideoFormatDescription)? {
        guard let cfg = VideoConfig.parse(payload) else { return nil }
        switch cfg.codec {
        case .h264:
            guard let (sps, pps) = parameterSets(fromConfig: cfg.annexB), let fd = formatDescription(sps: sps, pps: pps) else { return nil }
            return (.h264, fd)
        case .hevc:
            guard let sets = hevcParameterSets(fromConfig: cfg.annexB), let fd = formatDescription(codec: .hevc, parameterSets: sets) else { return nil }
            return (.hevc, fd)
        }
    }

    /// 一段 AVCC 資料 → 可直接送進 AVSampleBufferDisplayLayer / VTDecompressionSession 的 CMSampleBuffer。
    static func sampleBuffer(avcc: Data, format: CMVideoFormatDescription, ptsMicros: UInt64, key: Bool, displayImmediately: Bool) -> CMSampleBuffer? {
        guard !avcc.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return nil }
        let copied = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(clamping: ptsMicros), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if displayImmediately {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if !key {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}

/// 封包 → CMSampleBuffer 的狀態機，對應 index.html 的 configure() / handlePacket()：
/// config 建立格式描述並要求下一個關鍵幀；差分幀在拿到關鍵幀之前一律丟棄；壞掉時要求新的關鍵幀。
final class VideoAssembler {
    var onSample: ((CMSampleBuffer) -> Void)?
    var onFormat: ((CMVideoFormatDescription) -> Void)?
    var onNeedKeyframe: (() -> Void)?
    /// 回傳 false 代表顯示端還沒準備好收下一幀（會丟掉差分幀並要求新的關鍵幀）。
    var isReady: (() -> Bool)?
    var displayImmediately = true

    private var format: CMVideoFormatDescription?
    private(set) var codec: VideoCodec = .h264
    private var configBytes = Data()
    private var needKey = true
    private(set) var droppedDeltas = 0

    func reset() {
        format = nil
        configBytes = Data()
        needKey = true
    }

    func handle(_ p: Packet) {
        switch p.kind {
        case .config: configure(p.payload)
        case .key: emit(p, key: true)
        case .delta: emit(p, key: false)
        case .keepalive, .none: break
        }
    }

    private func configure(_ payload: Data) {
        if payload == configBytes, format != nil { return }
        guard let (codec, fd) = H264.formatDescription(fromConfig: payload) else { return }
        format = fd
        self.codec = codec
        configBytes = payload
        needKey = true
        onFormat?(fd)
    }

    private func emit(_ p: Packet, key: Bool) {
        guard let format else { return }
        if key { needKey = false } else if needKey { return }
        if !key, isReady?() == false {
            droppedDeltas += 1
            needKey = true
            onNeedKeyframe?()
            return
        }
        guard let sb = H264.sampleBuffer(avcc: H264.toAVCC(p.payload), format: format, ptsMicros: p.pts, key: key, displayImmediately: displayImmediately) else {
            needKey = true
            onNeedKeyframe?()
            return
        }
        onSample?(sb)
    }

    /// 顯示端壞掉（例如 renderer.status == .failed）時呼叫。
    func invalidate() {
        needKey = true
        onNeedKeyframe?()
    }
}
