import AppKit
import AudioToolbox
import CoreAudio
import CoreMedia
@preconcurrency import ScreenCaptureKit

// Game audio -> iPhone, OUTSIDE the game (nothing is injected): ScreenCaptureKit captures the game's app audio only (no other app, not this
// process), 48 kHz stereo Float32 -> AAC-ELD (AudioConverter, 128 kbit/s; AAC-LC if the ELD encoder is missing) -> packets on loopback.
//
//   audio serve <pid> <port>     capture app `pid`; listen on 127.0.0.1:<port>; the first line a client sends is {"token":"..."} (PLAYTOUCH_TOKEN)
//   audio selftest [seconds]     encode a 440 Hz sine and write the packets to stdout (no permissions needed; used by the iOS decoder test)
//   audio output get             {"muted":bool|null,"volume":float|null,"canMute":bool}  -- the default output device
//   audio output set <0|1|-> <volume|->   set mute and/or volume ("-" = leave alone); prints the same JSON afterwards
//
// Packets (same framing as FrameTap's video): [u32 BE length][u8 type][u64 BE pts][payload]; length counts everything after itself.
//   type 0 config (pts 0): JSON {"codec":"aace"|"aac","sampleRate":48000,"channels":2,"frameSamples":512,"bitrate":128000,"asc":"<b64>","cookie":"<b64>"}
//   type 1 audio: payload = [u8 n]{[u16 BE size][AAC frame]} x n (n = 2: ~21 ms per packet), pts = capture time of the first frame in
//          microseconds on CLOCK_UPTIME_RAW (the clock of FrameTap's ftNow(); host.py subtracts the video stream's pts base before relaying).
// Exit codes: 0 clean (stdin closed / selftest done), 1 capture failed (host.py restarts it while someone listens), 2 bad arguments.

func makePacket(type: UInt8, ptsUs: UInt64, payload: Data) -> Data {
    var data = Data(capacity: 13 + payload.count)
    withUnsafeBytes(of: UInt32(9 + payload.count).bigEndian) { data.append(contentsOf: $0) }
    data.append(type)
    withUnsafeBytes(of: ptsUs.bigEndian) { data.append(contentsOf: $0) }
    data.append(payload)
    return data
}

/// The ES_Descriptor Core Audio calls the "magic cookie" -> the raw AudioSpecificConfig inside it (what WebCodecs wants as `description`).
func extractASC(_ cookie: Data) -> Data {
    let b = [UInt8](cookie)
    var i = 0
    func length() -> Int? {
        var n = 0
        for _ in 0..<4 {
            guard i < b.count else { return nil }
            let v = Int(b[i]); i += 1
            n = (n << 7) | (v & 0x7F)
            if v & 0x80 == 0 { return n }
        }
        return nil
    }
    while i < b.count {
        let tag = b[i]; i += 1
        guard let size = length() else { break }
        if tag == 0x03 { i += 3 }                    // ES_ID (2) + flags (1); the flags are 0 for Core Audio's cookies
        else if tag == 0x04 { i += 13 }              // objectType, streamType, bufferSize, max / avg bitrate
        else if tag == 0x05 { return i + size <= b.count ? Data(b[i..<(i + size)]) : Data() }
        else { i += size }
    }
    return cookie   // already a bare ASC (or unknown): hand it on unchanged
}

final class AACEncoder {
    private var converter: AudioConverterRef?
    let codec: String
    let bitrate: UInt32
    private(set) var frameSamples = 512
    private(set) var cookie = Data()
    private var fifo = [Float]()      // interleaved stereo
    private var fifoHead = 0          // index (in floats) of the first unread sample
    private var anchorUs: Double = 0  // capture time (us) of the first sample ever pushed after the last re-anchor
    private var consumedFrames = 0    // frames consumed since the anchor
    private var pending: [(pts: UInt64, data: Data)] = []
    var onPacket: ((Data) -> Void)?

    init?(bitrate: UInt32 = 128_000) {
        var input = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        self.bitrate = bitrate
        var made: AudioConverterRef?
        var chosen = "aace"
        for (format, name) in [(kAudioFormatMPEG4AAC_ELD, "aace"), (kAudioFormatMPEG4AAC, "aac")] {
            var output = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: format, mFormatFlags: 0, mBytesPerPacket: 0,
                mFramesPerPacket: 0, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
            if AudioConverterNew(&input, &output, &made) == noErr, made != nil { chosen = name; break }
            made = nil
        }
        guard let converter = made else { return nil }
        self.converter = converter
        codec = chosen
        var rate = bitrate
        _ = AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)   // best effort: the codec clamps to its range
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioConverterGetProperty(converter, kAudioConverterCurrentOutputStreamDescription, &size, &description) == noErr, description.mFramesPerPacket > 0 {
            frameSamples = Int(description.mFramesPerPacket)
        }
        var cookieSize: UInt32 = 0
        if AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &cookieSize, nil) == noErr, cookieSize > 0 {
            var bytes = [UInt8](repeating: 0, count: Int(cookieSize))
            if AudioConverterGetProperty(converter, kAudioConverterCompressionMagicCookie, &cookieSize, &bytes) == noErr { cookie = Data(bytes[0..<Int(cookieSize)]) }
        }
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    var configPacket: Data {
        let json: [String: Any] = ["codec": codec, "sampleRate": 48000, "channels": 2, "frameSamples": frameSamples, "bitrate": Int(bitrate),
                                   "asc": extractASC(cookie).base64EncodedString(), "cookie": cookie.base64EncodedString()]
        return makePacket(type: 0, ptsUs: 0, payload: (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
    }

    /// Interleaved stereo Float32. `ptsUs` = capture time of the first frame. A gap bigger than 30 ms re-anchors the timeline.
    func push(_ samples: UnsafeBufferPointer<Float>, ptsUs: Double) {
        let expected = anchorUs + Double(consumedFrames + (fifo.count - fifoHead) / 2) / 48000 * 1e6
        if fifo.count == fifoHead || abs(ptsUs - expected) > 30_000 {
            fifo.removeAll(keepingCapacity: true); fifoHead = 0
            anchorUs = ptsUs; consumedFrames = 0
        }
        fifo.append(contentsOf: samples)
        drain()
    }

    private final class Feed { var pointer: UnsafeMutablePointer<Float>?; var frames = 0 }

    private func drain() {
        guard let converter else { return }
        while (fifo.count - fifoHead) / 2 >= frameSamples {
            let feed = Feed()
            var frame = [Float](fifo[fifoHead..<(fifoHead + frameSamples * 2)])
            let produced: Data? = frame.withUnsafeMutableBufferPointer { buffer in
                feed.pointer = buffer.baseAddress; feed.frames = frameSamples
                var packets: UInt32 = 1
                var out = [UInt8](repeating: 0, count: 2048)
                var description = AudioStreamPacketDescription()
                var status: OSStatus = noErr
                var size = 0
                out.withUnsafeMutableBytes { outBytes in
                    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 2048, mData: outBytes.baseAddress))
                    let callback: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, _, userData in
                        let feed = Unmanaged<Feed>.fromOpaque(userData!).takeUnretainedValue()
                        guard let pointer = feed.pointer, feed.frames > 0 else { ioPackets.pointee = 0; return 1 }   // 1 = "no more input right now"
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(feed.frames * 8), mData: pointer)
                        ioPackets.pointee = UInt32(feed.frames)
                        feed.pointer = nil; feed.frames = 0
                        return noErr
                    }
                    status = AudioConverterFillComplexBuffer(converter, callback, Unmanaged.passUnretained(feed).toOpaque(), &packets, &list, &description)
                    size = Int(list.mBuffers.mDataByteSize)
                }
                guard packets == 1, status == noErr || status == 1 else { return nil }
                let start = Int(description.mStartOffset)
                return Data(out[start..<min(out.count, start + Int(description.mDataByteSize > 0 ? description.mDataByteSize : UInt32(size)))])
            }
            fifoHead += frameSamples * 2
            consumedFrames += frameSamples
            if fifoHead > 96_000 { fifo.removeFirst(fifoHead); fifoHead = 0 }
            if let produced, !produced.isEmpty {
                let pts = UInt64(max(0, anchorUs + Double(consumedFrames - frameSamples) / 48000 * 1e6))
                pending.append((pts, produced))
                if pending.count == 2 { flush() }
            }
        }
    }

    private func flush() {
        guard let first = pending.first else { return }
        var payload = Data([UInt8(pending.count)])
        for frame in pending {
            withUnsafeBytes(of: UInt16(frame.data.count).bigEndian) { payload.append(contentsOf: $0) }
            payload.append(frame.data)
        }
        pending.removeAll()
        onPacket?(makePacket(type: 1, ptsUs: first.pts, payload: payload))
    }
}

// MARK: loopback server (one client at a time: host.py)

final class LoopbackServer: @unchecked Sendable {
    private let lock = NSLock()
    private var client: Int32 = -1
    private let token: String
    var greeting: (() -> Data)?

    init(port: UInt16, token: String) throws {
        self.token = token
        let server = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(server, 2) == 0 else { close(server); throw NSError(domain: "Audio", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "cannot listen on 127.0.0.1:\(port)"]) }
        Thread.detachNewThread { [self] in
            while true {
                let fd = accept(server, nil, nil)
                if fd < 0 { if errno == EINTR { continue }; return }
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var send = timeval(tv_sec: 0, tv_usec: 300_000)
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
                var line = [UInt8](); var byte: UInt8 = 0
                while line.count < 512, recv(fd, &byte, 1, 0) == 1, byte != 10 { line.append(byte) }
                let ok = (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])?["token"] as? String == self.token && !self.token.isEmpty
                guard ok else { close(fd); continue }
                lock.lock()
                if client >= 0 { close(client) }
                client = fd
                lock.unlock()
                if let hello = greeting?() { _ = self.write(hello) }
            }
        }
    }

    /// Never blocks longer than the send timeout; a client that cannot keep up is dropped (it reconnects and gets a fresh config).
    @discardableResult func write(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard client >= 0 else { return false }
        let ok = data.withUnsafeBytes { raw -> Bool in
            var sent = 0
            while sent < raw.count {
                let n = send(client, raw.baseAddress! + sent, raw.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        if !ok { close(client); client = -1 }
        return ok
    }
}

// MARK: ScreenCaptureKit (the game's app only)

final class AppAudio: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let encoder: AACEncoder
    let queue = DispatchQueue(label: "playtouch.audio", qos: .userInteractive)
    private var warnedClock = false
    init(encoder: AACEncoder) { self.encoder = encoder }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, sampleBuffer.numSamples > 0,
              let format = sampleBuffer.formatDescription?.audioStreamBasicDescription else { return }
        let seconds = sampleBuffer.presentationTimeStamp.seconds
        let ptsUs = seconds * 1e6
        if !warnedClock {   // SCK stamps with the host clock (= CLOCK_UPTIME_RAW); say so loudly if this machine disagrees
            warnedClock = true
            let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e3
            if abs(now - ptsUs) > 5_000_000 { fputs("Audio: sample clock differs from CLOCK_UPTIME_RAW by \(Int((now - ptsUs) / 1000)) ms\n", stderr) }
        }
        let frames = sampleBuffer.numSamples
        let channels = Int(format.mChannelsPerFrame)
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var stereo = [Float](repeating: 0, count: frames * 2)
        try? sampleBuffer.withAudioBufferList { list, _ in
            guard channels >= 1, list.count >= 1 else { return }
            func sample(_ channel: Int, _ frame: Int) -> Float {
                if planar {
                    guard channel < list.count, let data = list[channel].mData else { return 0 }
                    return data.assumingMemoryBound(to: Float.self)[frame]
                }
                guard let data = list[0].mData else { return 0 }
                return data.assumingMemoryBound(to: Float.self)[frame * channels + channel]
            }
            for frame in 0..<frames {
                stereo[frame * 2] = sample(0, frame)
                stereo[frame * 2 + 1] = sample(min(1, channels - 1), frame)
            }
        }
        stereo.withUnsafeBufferPointer { encoder.push($0, ptsUs: ptsUs) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fputs("Audio capture stopped: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

// MARK: default output device: mute / volume (so the Mac stays quiet while the phone plays the game)

enum Output {
    static func device() -> AudioDeviceID {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }
    static func address(_ selector: AudioObjectPropertySelector, _ element: UInt32 = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
    }
    static func settable(_ id: AudioDeviceID, _ a: AudioObjectPropertyAddress) -> Bool {
        var a = a
        var yes = DarwinBoolean(false)
        return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &yes) == noErr && yes.boolValue
    }
    static func getUInt32(_ id: AudioDeviceID, _ a: AudioObjectPropertyAddress) -> UInt32? {
        var a = a, v: UInt32 = 0, size = UInt32(4)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }
    static func getFloat(_ id: AudioDeviceID, _ a: AudioObjectPropertyAddress) -> Float32? {
        var a = a, v: Float32 = 0, size = UInt32(4)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }
    @discardableResult static func set<T: BitwiseCopyable>(_ id: AudioDeviceID, _ a: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var a = a, v = value
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }
    /// Volume elements: the main element if the device has one, else channels 1 and 2.
    static func volumeElements(_ id: AudioDeviceID) -> [UInt32] {
        let main = address(kAudioDevicePropertyVolumeScalar)
        if settable(id, main) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter { settable(id, address(kAudioDevicePropertyVolumeScalar, $0)) }
    }
    static func state() -> [String: Any] {
        let id = device()
        let mute = address(kAudioDevicePropertyMute)
        let canMute = settable(id, mute)
        let elements = volumeElements(id)
        return ["muted": canMute ? (getUInt32(id, mute).map { $0 != 0 } as Any) : NSNull(),
                "volume": elements.first.flatMap { getFloat(id, address(kAudioDevicePropertyVolumeScalar, $0)) }.map { Double($0) } as Any? ?? NSNull(),
                "canMute": canMute, "canVolume": !elements.isEmpty]
    }
    static func apply(muted: Bool?, volume: Float?) {
        let id = device()
        if let muted { set(id, address(kAudioDevicePropertyMute), UInt32(muted ? 1 : 0)) }
        if let volume { for e in volumeElements(id) { set(id, address(kAudioDevicePropertyVolumeScalar, e), volume) } }
    }
}

func printJSON(_ value: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: value) { print(String(decoding: data, as: UTF8.self)) }
}

@main struct AudioHelper {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        guard args.count >= 2 else { fputs("usage: audio serve <pid> <port> | selftest [s] | output get|set\n", stderr); exit(2) }
        switch args[1] {
        case "output":
            if args.count == 3, args[2] == "get" { printJSON(Output.state()); exit(0) }
            if args.count == 5, args[2] == "set" {
                Output.apply(muted: args[3] == "-" ? nil : args[3] == "1", volume: args[4] == "-" ? nil : Float(args[4]).map { max(0, min(1, $0)) })
                printJSON(Output.state()); exit(0)
            }
            exit(2)
        case "selftest":
            guard let encoder = AACEncoder() else { fputs("Audio: no AAC encoder\n", stderr); exit(1) }
            let seconds = args.count > 2 ? (Double(args[2]) ?? 1) : 1
            FileHandle.standardOutput.write(encoder.configPacket)
            encoder.onPacket = { FileHandle.standardOutput.write($0) }
            var phase = 0.0
            let chunk = 480, total = Int(seconds * 48000) / chunk
            for n in 0..<total {
                var block = [Float](repeating: 0, count: chunk * 2)
                for i in 0..<chunk { let v = Float(0.5 * sin(phase)); block[i * 2] = v; block[i * 2 + 1] = v; phase += 2 * .pi * 440 / 48000 }
                block.withUnsafeBufferPointer { encoder.push($0, ptsUs: 1_000_000 + Double(n * chunk) / 48000 * 1e6) }
            }
            exit(0)
        case "serve":
            guard args.count == 4, let pid = Int32(args[2]), let port = UInt16(args[3]), port >= 1024,
                  let token = ProcessInfo.processInfo.environment["PLAYTOUCH_TOKEN"], token.count >= 32 else { exit(2) }
            _ = NSApplication.shared
            NSApplication.shared.setActivationPolicy(.accessory)
            guard let encoder = AACEncoder() else { fputs("Audio: no AAC encoder\n", stderr); exit(1) }
            let server: LoopbackServer
            do { server = try LoopbackServer(port: port, token: token) } catch { fputs("Audio: \(error.localizedDescription)\n", stderr); exit(1) }
            server.greeting = { encoder.configPacket }
            encoder.onPacket = { server.write($0) }
            Thread.detachNewThread {   // host.py closes our stdin when it exits: do not outlive it
                while readLine() != nil {}
                exit(0)
            }
            do {
                var app: SCRunningApplication?
                var display: SCDisplay?
                for _ in 0..<120 {   // the game's windows may not exist yet
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    app = content.applications.first { $0.processID == pid }
                    display = content.displays.first
                    if app != nil, display != nil { break }
                    try await Task.sleep(for: .milliseconds(500))
                }
                guard let app, let display else { fputs("Audio: game app \(pid) not found\n", stderr); exit(1) }
                let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
                let config = SCStreamConfiguration()
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48000
                config.channelCount = 2
                config.width = 2; config.height = 2   // no screen output is registered; keep the unused video side as small and slow as the API allows
                config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                config.showsCursor = false
                let output = AppAudio(encoder: encoder)
                let stream = SCStream(filter: filter, configuration: config, delegate: output)
                try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
                try await stream.startCapture()
                fputs("Audio capture running for pid \(pid), \(encoder.codec) \(encoder.frameSamples) samples/frame\n", stderr)
                while true { try await Task.sleep(for: .seconds(3600)) }
            } catch {
                fputs("Audio: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        default:
            exit(2)
        }
    }
}
