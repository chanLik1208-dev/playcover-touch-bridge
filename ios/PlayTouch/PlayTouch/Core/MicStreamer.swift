import Foundation
import AVFoundation

// 麥克風（iPhone -> 遊戲，進到遊戲裡面）：AVAudioEngine 抓麥克風 -> 轉成 16 kHz 單聲道 Int16 -> POST /mic 一條長的 chunked 上傳
// host.py 會切成 20 ms 一包送給遊戲裡的 Mic.m。預設關，只在使用者打開「麥克風」時才請求權限、才開始抓。

/// 一次 POST /mic 長連線上傳。write() 可以從任何執行緒呼叫，不會卡住：host 慢了就丟掉（延遲比完整更重要）。
final class MicUploader: NSObject, DataSink, @unchecked Sendable {
    private let queue = DispatchQueue(label: "playtouch.mic")
    private let lock = NSLock()
    private var input: InputStream?
    private var output: OutputStream?
    private var session: URLSession?
    private var delegate: PinningDelegate?
    private var task: URLSessionDataTask?
    private var finished = false
    private var status = 0
    private(set) var sentBytes = 0, dropped = 0
    var onEnd: ((Error?) -> Void)?   // 上傳結束（host 關掉、網路斷、被新的上傳取代）；在 queue 上呼叫一次

    init(api: PlayTouchAPI, pins: PinStore) {
        super.init()
        Stream.getBoundStreams(withBufferSize: 16384, inputStream: &input, outputStream: &output)
        output?.open()
        let d = PinningDelegate(endpoint: api.link.endpoint, pins: pins)
        d.dataSink = self
        let stream = input
        d.bodyStream = { stream }
        delegate = d
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 0
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.networkServiceType = .voice
        let ops = OperationQueue()
        ops.underlyingQueue = queue
        ops.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: config, delegate: d, delegateQueue: ops)
        session = s
        var request = api.streamRequest(path: "/mic")
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        task = s.uploadTask(withStreamedRequest: request)
    }

    func start() { task?.resume() }

    func write(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !finished, let output, output.hasSpaceAvailable else { dropped += 1; return }
        let n = data.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: data.count) }
        if n > 0 { sentBytes += n } else { dropped += 1 }
    }

    func stop() {
        lock.lock()
        finished = true
        output?.close()
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
    }

    // MARK: DataSink（queue 上）
    func didReceive(response: URLResponse, task: URLSessionTask) { status = (response as? HTTPURLResponse)?.statusCode ?? 0 }
    func didReceive(data: Data, task: URLSessionTask) {}
    func didComplete(task: URLSessionTask, error: Error?) {
        lock.lock(); let already = finished; finished = true; output?.close(); lock.unlock()
        delegate?.dataSink = nil
        if already { return }
        var failure = error
        if failure == nil, status >= 400 { failure = status == 403 ? APIError.unauthorized : APIError.http(status, status == 503 ? NSLocalizedString("The game could not open its microphone input.", comment: "") : "") }
        onEnd?(failure)
    }
}

/// 抓麥克風、轉格式、交給目前的 MicUploader。上傳斷了會自動重連（麥克風繼續抓）。
final class MicStreamer: @unchecked Sendable {
    private let api: PlayTouchAPI
    private let pins: PinStore
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var uploader: MicUploader?
    private var running = false
    private var bytes: [(t: Double, n: Int)] = []
    private(set) var error = ""
    var onChange: (() -> Void)?

    init(api: PlayTouchAPI, pins: PinStore) { self.api = api; self.pins = pins }

    var kbps: Int {
        lock.lock(); defer { lock.unlock() }
        let now = nowMicros()
        bytes.removeAll { now - $0.t > 2_000_000 }
        return Int((Double(bytes.reduce(0) { $0 + $1.n }) * 8 / 1000 / 2).rounded())
    }

    /// 抓麥克風（呼叫前要有權限、AVAudioSession 已是 playAndRecord）
    func start() throws {
        let input = engine.inputNode
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: hardware, to: target) else {
            throw NSError(domain: "PlayTouch", code: 1, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("No microphone input available.", comment: "")])
        }
        lock.lock(); running = true; lock.unlock()
        input.installTap(onBus: 0, bufferSize: 960, format: hardware) { [weak self] buffer, _ in
            guard let self else { return }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / hardware.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var supplied = false
            var failure: NSError?
            converter.convert(to: out, error: &failure) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return buffer
            }
            guard failure == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
            let data = Data(bytes: samples, count: Int(out.frameLength) * 2)   // Int16 小端（iPhone 就是小端）
            self.lock.lock()
            let current = self.uploader
            self.bytes.append((nowMicros(), data.count))
            self.lock.unlock()
            current?.write(data)
        }
        engine.prepare()
        try engine.start()
        connect()
    }

    /// 開一條新的上傳；失敗就等一下再重連（只要還在跑）
    private func connect() {
        lock.lock()
        guard running else { lock.unlock(); return }
        let u = MicUploader(api: api, pins: pins)
        uploader = u
        lock.unlock()
        u.onEnd = { [weak self] err in
            guard let self else { return }
            self.lock.lock(); let stillRunning = self.running && self.uploader === u; self.lock.unlock()
            guard stillRunning else { return }
            self.error = err?.localizedDescription ?? ""
            self.onChange?()
            if let e = err as? APIError, e.isFatal { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self.connect() }
        }
        u.start()
        error = ""
    }

    func stop() {
        lock.lock()
        running = false
        let u = uploader
        uploader = nil
        lock.unlock()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        u?.stop()
    }

    #if os(iOS)
    static func requestPermission() async -> Bool {
        await withCheckedContinuation { c in AVAudioApplication.requestRecordPermission { c.resume(returning: $0) } }
    }
    #endif
}
