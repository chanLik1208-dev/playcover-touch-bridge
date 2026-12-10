import Foundation
import CoreMedia
import CoreGraphics
import ImageIO

/// 一次遊玩連線：偵測模式（/settings 的 inject）、狀態輪詢（status / keepalive）、觸控送出、影像（full: /stream，minimal: /frame）。
/// 邏輯對照 index.html。UI 層只需要接上回呼並呼叫 `touch(...)`。
@MainActor
final class PlaySession {
    enum Mode { case full, minimal }

    let link: Link
    let api: PlayTouchAPI
    private let pins: PinStore

    // 回呼（UI 層設定）
    var onStatus: ((String) -> Void)?
    var onMode: ((Mode) -> Void)?
    var onAspect: ((Double) -> Void)?
    var onConnected: (() -> Void)?                 // 第一次成功連上（可用來存進 Keychain）
    var onFatal: ((String) -> Void)?               // 不可重試的錯誤（憑證變了、token 被拒）
    var onKeyboard: ((KeyboardState) -> Void)?     // 每次狀態輪詢都會呼叫（遊戲的文字框是否取得焦點、鍵盤種類）
    var onClearFingers: (() -> Void)?              // 本地觸控被清掉時（讓 view 同步清掉自己的手指表）
    var onImage: ((CGImage) -> Void)?              // minimal
    nonisolated(unsafe) var onSample: ((CMSampleBuffer) -> Void)?   // full；在串流 queue 上呼叫
    nonisolated(unsafe) var onFlushVideo: (() -> Void)?
    nonisolated(unsafe) var isDisplayReady: (() -> Bool)?

    private(set) var mode: Mode = .minimal
    private(set) var connected = false
    private(set) var targetFPS = 60
    private(set) var streamWidth = 960
    private(set) var displayFPS = 0
    private(set) var statusText = ""
    private(set) var settings: StreamSettings?
    private(set) var hostSizes: HostStatus?             // 最近一次 status 的 window / drawable / encoded（只用來顯示）
    private(set) var viewport: ViewportSize?            // 這支手機的畫面像素（UI 層回報）
    private var viewportSent: ViewportSize?             // host 已經收到的那一個
    private var viewportTask: Task<Void, Never>?

    private var textQueue: [TextOp] = []
    private var textSending = false
    private(set) var textSettledAt = Date.distantPast   // 最後一個文字操作送完的時間
    private(set) var keyboard = KeyboardState.inactive
    private var queue = TouchQueue()
    private var active = Set<Int>()
    private var sending = false
    private var tasks: [Task<Void, Never>] = []
    private var firstConnectReported = false
    private var lastKeyRequest = Date.distantPast
    private let counter = FrameCounter()

    init(link: Link, pins: PinStore) {
        self.link = link
        self.pins = pins
        api = PlayTouchAPI(link: link, pins: pins)
    }

    var fingerCount: Int { active.count }

    // MARK: 生命週期
    func start() {
        guard tasks.isEmpty else { return }
        tasks = [Task { [weak self] in await self?.run() }]
    }

    /// 背景 / 斷線：停掉所有工作、放開所有觸控並通知 host。
    func pause() async {
        tasks.forEach { $0.cancel() }
        tasks = []
        viewportTask?.cancel()
        viewportSent = nil   // 重新連線後再送一次
        clearLocal()
        connected = false
        textQueue.removeAll()
        publishKeyboard(.inactive)
        _ = try? await api.input("reset")
    }

    func shutdown() async {
        await pause()
        api.invalidate()
    }

    private func setStatus(_ s: String) {
        statusText = s
        onStatus?(s)
    }

    private func handle(_ error: Error) -> Bool {
        if let e = error as? APIError, e.isFatal {
            onFatal?(e.localizedDescription)
            return true
        }
        return false
    }

    private func run() async {
        // 1. 偵測模式；host 還沒準備好就一直重試
        while !Task.isCancelled {
            do {
                let r = try await api.settings()
                mode = r.inject == "full" ? .full : .minimal
                settings = r.settings
                targetFPS = r.settings.fps
                streamWidth = r.settings.width
                break
            } catch {
                if Task.isCancelled { return }
                if handle(error) { return }
                setStatus(NSLocalizedString("Connecting…", comment: ""))
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        if Task.isCancelled { return }
        onMode?(mode)
        if !firstConnectReported {
            firstConnectReported = true
            onConnected?()
        }
        // 2. 一開始先放開所有觸控（和 index.html 的 reset() 一樣）
        do {
            _ = try await api.input("reset")
            connected = true
        } catch {
            if handle(error) { return }
        }
        tasks.append(Task { [weak self] in await self?.pollLoop() })
        tasks.append(Task { [weak self] in await self?.statsLoop() })
        switch mode {
        case .full: tasks.append(Task { [weak self] in await self?.streamLoop() })
        case .minimal: tasks.append(Task { [weak self] in await self?.frameLoop() })
        }
    }

    // MARK: 狀態輪詢（900 ms）
    private func pollLoop() async {
        while !Task.isCancelled {
            do {
                let s = try await api.input(active.isEmpty ? "status" : "keepalive")
                if s.windowReady != true { throw APIError.http(0, NSLocalizedString("Open the game window on the Mac", comment: "")) }
                if mode == .minimal, let w = s.width, let h = s.height, h > 0 { onAspect?(w / h) }
                connected = true
                hostSizes = s
                publishKeyboard(s.keyboard ?? .inactive)
                await pushViewport()
                if active.isEmpty { setStatus(summary()) }
            } catch {
                if Task.isCancelled { return }
                if handle(error) { return }
                connected = false
                setStatus(error.localizedDescription)
            }
            try? await Task.sleep(nanoseconds: 900_000_000)
        }
    }

    private func statsLoop() async {
        var last = Date()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let now = Date()
            displayFPS = Int((Double(counter.take()) / now.timeIntervalSince(last)).rounded())
            last = now
        }
    }

    func summary() -> String {
        var text = "\(displayFPS)/\(targetFPS) fps · \(streamWidth) px"
        if let w = hostSizes?.window {   // full 模式：Mac 視窗 → 串流尺寸，方便看自適應有沒有生效
            text += "\n" + String(format: NSLocalizedString("Mac %@ · stream %@", comment: ""), w.text, hostSizes?.encoded?.text ?? "?")
        }
        return text
    }

    // MARK: 自適應畫面
    /// UI 層在 bounds / 旋轉改變時呼叫（`Viewport.pixels` 算好的值）。相同的值不重送；連續變動 250 ms 內合併成最後一個。
    func setViewport(_ v: ViewportSize?) {
        guard v != viewport else { return }
        viewport = v
        viewportTask?.cancel()
        viewportTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            await self?.pushViewport()
        }
    }

    /// 還沒連上就先不送（連上之後 pollLoop 會補送）；網路失敗下一輪再試，host 明確拒絕（4xx）就不重試。
    private func pushViewport() async {
        guard connected, let v = viewport, v != viewportSent else { return }
        do {
            try await api.viewport(v)
            viewportSent = v
        } catch {
            if Task.isCancelled || handle(error) { return }
            if case APIError.http(let code, _) = error, (400..<500).contains(code) { viewportSent = v }
        }
    }

    /// 目前串流設定（含 codec）。
    func refreshSettings() async throws -> StreamSettings {
        let r = try await api.settings()
        settings = r.settings
        targetFPS = r.settings.fps
        streamWidth = r.settings.width
        return r.settings
    }

    /// POST /settings。host 會用新設定重建編碼器並送出新的 config + 關鍵幀（codec 變了也一樣）。
    func apply(_ s: StreamSettings) async throws {
        let applied = try await api.postSettings(s)
        settings = applied
        targetFPS = applied.fps
        streamWidth = applied.width
    }

    // MARK: 文字（遠端鍵盤）
    private func publishKeyboard(_ k: KeyboardState) {
        keyboard = k
        onKeyboard?(k)
    }

    /// 文字操作依序送出（上一個回來才送下一個，順序不能亂）。失敗只顯示在狀態列，不會中斷連線。
    func sendText(_ ops: [TextOp]) {
        textQueue.append(contentsOf: ops)
        guard !textSending, !textQueue.isEmpty else { return }
        textSending = true
        Task { [weak self] in
            guard let self else { return }
            while !self.textQueue.isEmpty {
                let op = self.textQueue.removeFirst()
                do {
                    try await self.api.text(op)
                } catch {
                    if Task.isCancelled || self.handle(error) { break }
                    self.setStatus(error.localizedDescription)
                }
            }
            self.textSending = false
            self.textSettledAt = Date()
        }
    }

    /// 還有文字操作在路上（這時候不要用 host 回報的文字覆蓋本地文字）
    var hasPendingText: Bool { textSending || !textQueue.isEmpty }

    // MARK: 觸控
    /// 新手指可否被接受（尚未連上時 index.html 一樣忽略）
    var acceptsTouches: Bool { connected }

    func touch(_ e: TouchEvent) {
        switch e.phase {
        case "down": active.insert(e.id)
        case "up", "cancel": active.remove(e.id)
        default: break
        }
        queue.push(e)
    }

    /// 由 CADisplayLink 每個畫面呼叫；上一批還沒回來就先累積（move 會合併）。
    func flushTouches() {
        guard !sending, !queue.isEmpty else { return }
        sending = true
        Task { [weak self] in
            guard let self else { return }
            do {
                while !self.queue.isEmpty {
                    let batch = self.queue.take()
                    try await self.api.input("touch", events: batch)
                }
                self.connected = true
                self.setStatus(String(format: NSLocalizedString("%d fingers · LAN", comment: ""), self.active.count))
            } catch {
                if !self.handle(error) {
                    self.clearLocal()
                    self.connected = false
                    self.setStatus(error.localizedDescription)
                }
            }
            self.sending = false
        }
    }

    func clearLocal() {
        queue.removeAll()
        active.removeAll()
        onClearFingers?()
    }

    /// 「放開所有觸控」
    func releaseAll() async {
        clearLocal()
        do {
            _ = try await api.input("reset")
            connected = true
            setStatus(summary())
        } catch {
            connected = false
            setStatus(error.localizedDescription)
        }
    }

    // MARK: full 模式：H.264 串流
    private func requestKeyframe() {
        let now = Date()
        guard now.timeIntervalSince(lastKeyRequest) >= 1 else { return }
        lastKeyRequest = now
        let api = self.api
        Task.detached { await api.keyframe() }
    }

    private func streamLoop() async {
        var httpFailures = 0
        while !Task.isCancelled {
            let assembler = VideoAssembler()
            let counter = self.counter
            assembler.isReady = { [weak self] in self?.isDisplayReady?() ?? true }
            assembler.onSample = { [weak self] sb in
                self?.onSample?(sb)
                counter.add()
            }
            assembler.onNeedKeyframe = { [weak self] in Task { @MainActor in self?.requestKeyframe() } }
            assembler.onFormat = { [weak self] fd in
                let dims = CMVideoFormatDescriptionGetPresentationDimensions(fd, usePixelAspectRatio: true, useCleanAperture: true)
                if dims.height > 0 { let a = Double(dims.width / dims.height); Task { @MainActor in self?.onAspect?(a) } }
            }
            let receiver = StreamReceiver(api: api, pins: pins)
            receiver.onPacket = { assembler.handle($0) }
            onFlushVideo?()
            do {
                try await receiver.run()
                httpFailures = 0
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                if handle(error) { return }
                if case StreamError.http = error { httpFailures += 1 } else { httpFailures = 0 }
                setStatus(error.localizedDescription)
                if httpFailures >= 3 {
                    // 和 index.html 一樣：串流不可用就退回 JPEG（host 需要螢幕錄製權限）
                    mode = .minimal
                    onMode?(.minimal)
                    await frameLoop()
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
    }

    // MARK: minimal 模式：JPEG long-poll
    private func frameLoop() async {
        var number = -1
        while !Task.isCancelled {
            do {
                guard let (data, n) = try await api.frame(after: number) else { continue }
                let image = await Task.detached(priority: .userInitiated) { Self.decode(data) }.value
                guard let image else { throw APIError.http(0, NSLocalizedString("Image not available yet", comment: "")) }
                number = n
                if image.height > 0 { onAspect?(Double(image.width) / Double(image.height)) }
                onImage?(image)
                counter.add()
            } catch {
                if Task.isCancelled { return }
                if handle(error) { return }
                setStatus(NSLocalizedString("Connecting to image…", comment: ""))
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// 跨執行緒的畫面計數
final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    func take() -> Int { lock.lock(); defer { lock.unlock() }; let v = n; n = 0; return v }
}
