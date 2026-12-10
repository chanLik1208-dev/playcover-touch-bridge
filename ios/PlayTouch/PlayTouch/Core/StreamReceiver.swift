import Foundation

enum StreamError: LocalizedError {
    case http(Int)
    case badPacket
    var errorDescription: String? {
        switch self {
        case .http(let c): return "Video stream not available (\(c))"
        case .badPacket: return "Bad video packet"
        }
    }
}

/// 一次 GET /stream 長連線（chunked）。收到的資料交給 PacketParser，封包再交給 onPacket。
/// 所有回呼都在同一條 serial queue 上。`run()` 在連線結束（或被取消）時返回/丟錯。
final class StreamReceiver: DataSink, @unchecked Sendable {
    private let link: Link
    private let api: PlayTouchAPI
    private let pins: PinStore
    private let path: String
    private let queue = DispatchQueue(label: "playtouch.stream")
    var onPacket: ((Packet) -> Void)?   // 在 queue 上呼叫
    var onBytes: ((Int) -> Void)?

    private var parser = PacketParser()
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var delegate: PinningDelegate?
    private var cancelled = false
    private var failure: Error?

    init(api: PlayTouchAPI, pins: PinStore, path: String = "/stream") {
        self.api = api
        self.path = path
        link = api.link
        self.pins = pins
    }

    func run() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                queue.async { self.start(c) }
            }
        } onCancel: {
            queue.async { self.cancelled = true; self.task?.cancel() }
        }
    }

    private func start(_ c: CheckedContinuation<Void, Error>) {
        if cancelled { c.resume(throwing: CancellationError()); return }
        continuation = c
        parser = PacketParser()
        failure = nil
        let d = PinningDelegate(endpoint: link.endpoint, pins: pins)
        d.dataSink = self
        delegate = d
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15        // 閒置時 host 每 5 秒送 keepalive，超過就當斷線
        config.timeoutIntervalForResource = 0
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.networkServiceType = .responsiveData
        let ops = OperationQueue()
        ops.underlyingQueue = queue
        ops.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: config, delegate: d, delegateQueue: ops)
        session = s
        let t = s.dataTask(with: api.streamRequest(path: path))
        task = t
        t.resume()
    }

    private func finish(_ error: Error?) {
        let c = continuation
        continuation = nil
        task = nil
        session?.invalidateAndCancel()
        session = nil
        delegate?.dataSink = nil
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }

    // MARK: DataSink（都在 queue 上）
    func didReceive(response: URLResponse, task: URLSessionTask) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            failure = http.statusCode == 403 ? APIError.unauthorized : StreamError.http(http.statusCode)
            task.cancel()
        }
    }

    func didReceive(data: Data, task: URLSessionTask) {
        onBytes?(data.count)
        do {
            for p in try parser.feed(data) { onPacket?(p) }
        } catch {
            failure = StreamError.badPacket
            task.cancel()
        }
    }

    func didComplete(task: URLSessionTask, error: Error?) {
        if cancelled { finish(CancellationError()); return }
        if let failure { finish(failure); return }
        if let d = delegate, d.mismatch { finish(APIError.pinMismatch); return }
        finish(error ?? URLError(.networkConnectionLost))
    }
}
