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
    var onNotice: ((String) -> Void)?              // host 的提示（每則只呼叫一次，例如改用 120Hz 虛擬螢幕）
    private var shownNoticeId = 0
    var onConnected: (() -> Void)?                 // 第一次成功連上（可用來存進 Keychain）
    var onFatal: ((String) -> Void)?               // 不可重試的錯誤（憑證變了、token 被拒）
    var onKeyboard: ((KeyboardState) -> Void)?     // 每次狀態輪詢都會呼叫（遊戲的文字框是否取得焦點、鍵盤種類）
    var onHaptics: (([HapticEvent]) -> Void)?      // 遊戲的震動（從任何 /input 回覆撿出來，按到達順序）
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
    private var viewportSending = false                 // 一次只送一個（輪詢和 debounce 計時器都會呼叫 pushViewport）

    // 除錯資訊（延遲、位元率、協定）：計數器隨時在收集（很輕），ping / Mac 統計 / 上傳只在 debugLevel > 0 時做
    let debug = DebugCounters()
    var debugLevel = 0                        // 0 關、1 一行、2 完整（UI 層設定，記在 UserDefaults）
    private(set) var macStats: MacStats?
    private(set) var streamSize: DebugSnapshot.Size?
    private(set) var decodedColour: String?                 // 解碼端看到的 primaries/transfer/matrix + range（來自串流的 format description）
    var viewMetrics: () -> (view: CGSize, scale: CGFloat, content: CGRect) = { (.zero, 1, .zero) }   // 由畫面層提供（點）
    private let debugID = "ios-" + String(UUID().uuidString.prefix(6)).lowercased()

    // 自適應畫質（預設自動；使用者手動選位元率 / 寬度就關掉）
    private(set) var autoOn = false
    private(set) var autoQuality: AutoQuality?
    private var autoCodec = ""
    private var autoApplying = false
    var onAutoState: (() -> Void)?

    // 遊戲聲音（Mac -> iPhone，不經過遊戲）與「Mac 靜音」
    let audioPlayer = AudioPlayer()
    private(set) var hostHasAudio = false               // /settings 的 audio：host 有聲音輔助程式
    private(set) var audioError = ""                    // 最近一次聲音串流失敗的原因（連上就清掉）
    var onAudioState: (() -> Void)?
    private(set) var audioWanted = true                 // UI 的「聲音」開關
    private(set) var muteWanted = false                 // UI 的「Mac 靜音」開關
    private(set) var micWanted = false                  // UI 的「麥克風」開關（預設關，不記住：每次都要使用者自己打開）
    private(set) var micError = ""
    private var mic: MicStreamer?
    var micKbps: Int { mic?.kbps ?? 0 }
    private var audioTask: Task<Void, Never>?
    private var muteTask: Task<Void, Never>?
    var audioKbps: Int { audioPlayer.kbps() }
    var audioBufferMs: Int { Int(audioPlayer.bufferMs.rounded()) }

    // 手把（iPhone 接的控制器 -> 遊戲）與震動（遊戲 -> iPhone）
    private(set) var padName: String?                   // iPhone 上的手把名稱；nil = 沒有
    private(set) var hostPads = 0                       // 遊戲端目前的虛擬手把數
    private(set) var hapticsReceived = 0                // 從遊戲收到的震動事件數
    private(set) var hapticsHooks = 0                   // 遊戲端已掛上的觸覺 hook 數
    private var padState: PadState?
    private var padDirty = false
    private var padSending = false
    private var padGate = PadGate()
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
        stopAudio()
        stopMic()
        await stopMute()
        viewportTask?.cancel()
        viewportSent = nil   // 重新連線後再送一次
        debug.reset()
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
                hostHasAudio = r.audio == true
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
        tasks.append(Task { [weak self] in await self?.debugLoop() })
        if mode == .full { tasks.append(Task { [weak self] in await self?.autoLoop() }) }
        applyAudioState()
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
                ingest(s)
                if s.windowReady != true { throw APIError.http(0, NSLocalizedString("Open the game window on the Mac", comment: "")) }
                if mode == .minimal, let w = s.width, let h = s.height, h > 0 { onAspect?(w / h) }
                connected = true
                hostSizes = s
                publishKeyboard(s.keyboard ?? .inactive)
                if let id = s.noticeId, id != shownNoticeId {
                    shownNoticeId = id
                    let english = Locale.preferredLanguages.first?.hasPrefix("zh") != true
                    if let text = english ? (s.noticeEn ?? s.notice) : s.notice, !text.isEmpty { onNotice?(text) }
                }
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

    // MARK: 除錯資訊
    /// 每 500 ms 一次 ping（RTT + 時鐘同步）；完整模式每秒抓 Mac 端統計；每 2 秒把快照交給 host（GET /stats 看得到）。
    private func debugLoop() async {
        var tick = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard connected, debugLevel > 0 || (audioWanted && hostHasAudio) || (autoOn && mode == .full) else { continue }
            tick += 1
            if debugLevel == 0, tick % 2 != 0 { continue }   // 只有聲音 / 自動畫質需要 RTT 和時鐘對齊：每秒一次就夠
            let t0 = nowMicros()
            if let r = try? await api.ping() {
                debug.addPing(ClockSample(t0: t0, t1: nowMicros(), server: r.nowUs), ptsBaseUs: r.ptsBaseUs ?? 0)
            }
            guard debugLevel > 0 else { continue }
            if debugLevel >= 2, mode == .full, tick % 2 == 0 { macStats = try? await api.macStats() }
            if tick % 4 == 0 { await api.postStats(id: debugID, debugSnapshot()) }
        }
    }

    func debugSnapshot() -> DebugSnapshot {
        var base = DebugSnapshot()
        let proto = link.scheme.uppercased()
        base.transport = mode == .full ? "\(proto) chunked /stream" : "\(proto) JPEG long-poll"
        base.codec = mode == .full ? (settings?.codec ?? "h264") : "jpeg"
        base.stream = streamSize
        base.render = hostSizes?.drawable.map { .init(w: $0.w, h: $0.h) }
        base.hostWindow = hostSizes?.window.map { .init(w: $0.w, h: $0.h) }
        base.targetFps = targetFPS
        let m = viewMetrics(), sc = Double(m.scale)
        if m.view.width > 0 {
            base.sizes = .init(view: .init(w: m.view.width, h: m.view.height), scale: sc, viewPx: .init(w: m.view.width * sc, h: m.view.height * sc),
                               decoded: streamSize, decodedColour: decodedColour,
                               contentRect: .init(x: m.content.minX, y: m.content.minY, w: m.content.width, h: m.content.height),
                               barsPx: .init(w: Double(m.content.minX) * sc, h: Double(m.content.minY) * sc))
        }
        return debug.fill(base, drawFps: displayFPS)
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
        guard connected, !viewportSending, let v = viewport, v != viewportSent else { return }
        viewportSending = true
        defer { viewportSending = false }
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
        var s = s
        if autoOn, var q = autoQuality, s.codec != autoCodec {   // 換 codec：自動畫質從那個 codec 的預設位元率重新開始
            autoCodec = s.codec
            q.reset(startBitrate: s.codec == "hevc" ? 20 : 25)
            autoQuality = q
            s.bitrate = q.bitrate; s.width = q.width
        }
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


    // MARK: 自適應畫質
    /// UI 的「自動」。開：控制器從 codec 的預設位元率 / 原生寬度開始；關：之後只有使用者手動選的值。
    func setAuto(_ on: Bool) {
        guard on != autoOn || (on && autoQuality == nil) else { return }
        autoOn = on
        autoQuality = nil
        onAutoState?()
    }

    /// 手機原生寬度（像素，橫向的長邊）；還不知道就 0
    private var nativePixels: Int { max(viewport?.w ?? 0, viewport?.h ?? 0) }

    /// 每秒一次：收集健康度 -> 控制器 -> 有變就 POST /settings（暫時值，host 不存檔）
    private func autoLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard autoOn, mode == .full, connected, let current = settings, !autoApplying else { continue }
            if autoQuality == nil {
                autoCodec = current.codec
                var q = AutoQuality(startBitrate: current.codec == "hevc" ? 20 : 25, nativeWidth: nativePixels)
                if (current.bitrate != 0 && current.bitrate != q.bitrate) || ![0, 2560].contains(current.width) { await applyAuto(&q, current) }   // 之前手動留下的值：換回自動的起點
                autoQuality = q
                onAutoState?()
            }
            guard var q = autoQuality else { continue }
            q.nativeWidth = nativePixels
            let sample = debug.health(targetKbps: q.bitrate * 1000, targetFps: targetFPS)
            let changed = q.update(sample, now: ProcessInfo.processInfo.systemUptime)
            if changed { await applyAuto(&q, current) }
            autoQuality = q
            if changed { onAutoState?() }
        }
    }

    private func applyAuto(_ q: inout AutoQuality, _ current: StreamSettings) async {
        var next = current
        next.bitrate = q.bitrate
        next.width = q.width
        autoApplying = true
        defer { autoApplying = false }
        if let applied = try? await api.postSettings(next, auto: true) {
            settings = applied
            streamWidth = applied.width
        }
    }

    /// 除錯行：auto: 18 Mbps 2560px — 原因
    func autoSummary() -> String {
        guard autoOn, mode == .full, let q = autoQuality else { return "" }
        return "\n" + q.summary(pixels: streamSize?.w ?? hostSizes?.encoded?.w ?? 0)
    }

    // MARK: 遊戲聲音（GET /audio）與 Mac 靜音（POST /mute 的租約）
    func setAudio(_ on: Bool) { audioWanted = on; applyAudioState() }
    func setMuteMac(_ on: Bool) { muteWanted = on; applyAudioState() }
    func setMic(_ on: Bool) {
        micWanted = on
        micError = ""
        if on { startMic() } else { stopMic() }
        onAudioState?()
    }

    /// 依兩個開關（和連線狀態）啟停聲音串流與靜音租約；pause() 會全部停掉，重新連線後 run() 再叫一次。
    func applyAudioState() {
        guard !tasks.isEmpty else { return }
        if audioWanted, hostHasAudio {
            if audioTask == nil { startAudio() }
        } else { stopAudio() }
        if micWanted { startMic() }
        if muteWanted { if muteTask == nil { startMute() } } else if muteTask != nil { Task { await stopMute() } }
        onAudioState?()
    }

    /// 要權限、把 AVAudioSession 換成 playAndRecord、抓麥克風並上傳。任何一步失敗就把開關關回去並顯示原因。
    private func startMic() {
        guard mic == nil else { return }
        let streamer = MicStreamer(api: api, pins: pins)
        mic = streamer
        streamer.onChange = { [weak self] in Task { @MainActor in self?.micError = streamer.error; self?.onAudioState?() } }
        Task { [weak self] in
            #if os(iOS)
            let allowed = await MicStreamer.requestPermission()
            guard allowed else { self?.micFailed(NSLocalizedString("Microphone access is off. Allow it in Settings.", comment: ""), streamer); return }
            AudioSessionConfig.apply(microphone: true)
            #endif
            do { try streamer.start() } catch { self?.micFailed(error.localizedDescription, streamer) }
        }
    }

    private func micFailed(_ message: String, _ streamer: MicStreamer) {
        guard mic === streamer else { return }
        streamer.stop()
        mic = nil
        micWanted = false
        micError = message
        onAudioState?()
        onNotice?(message)
    }

    private func stopMic() {
        guard let streamer = mic else { return }
        mic = nil
        streamer.stop()
        #if os(iOS)
        AudioSessionConfig.apply(microphone: false)
        #endif
    }

    private func startAudio() {
        let api = self.api, pins = self.pins, player = audioPlayer
        player.desiredDelayMs = { [debug] pts in debug.audioDelayMs(audioPtsUs: pts) }
        audioTask = Task { [weak self] in
            #if os(iOS)
            AudioSessionConfig.apply(microphone: self?.micWanted ?? false)   // 麥克風開著時要維持 playAndRecord
            #endif
            var failures = 0
            while !Task.isCancelled {
                let receiver = StreamReceiver(api: api, pins: pins, path: "/audio")
                player.reset()
                receiver.onPacket = { player.handle($0) }
                do {
                    try await receiver.run()
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled { break }
                    failures += 1
                    await MainActor.run { self?.audioError = error.localizedDescription; self?.onAudioState?() }
                    if let e = error as? APIError, e.isFatal { break }
                    if case StreamError.http(404) = error { break }   // 這個 host 沒有聲音
                }
                try? await Task.sleep(nanoseconds: UInt64(min(5, 1 + failures)) * 500_000_000)
            }
            player.reset()
        }
    }

    private func stopAudio() {
        audioTask?.cancel()
        audioTask = nil
        audioPlayer.reset()
    }

    private func startMute() {
        let api = self.api
        muteTask = Task {
            while !Task.isCancelled {
                await api.mute(true)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// 租約不再續了；也直接告訴 host 還原（host 自己 15 秒後也會還原）
    private func stopMute() async {
        guard muteTask != nil else { return }
        muteTask?.cancel()
        muteTask = nil
        await api.mute(false)
    }

    // MARK: 手把與震動
    /// 是否播放遊戲的震動（UI 層的「震動」開關）。關掉時請求不帶 hap，Mac 端不會為這支手機掛 hook 或排隊。
    var hapticsEnabled: Bool {
        get { api.wantsHaptics }
        set { api.wantsHaptics = newValue }
    }

    private func ingest(_ s: HostStatus) {
        if let n = s.pads { hostPads = n }
        if let n = s.hapHooks { hapticsHooks = n }
        if let events = s.haptics, !events.isEmpty {
            hapticsReceived += events.count
            if hapticsEnabled { onHaptics?(events) }
        }
    }

    /// 手把狀態改變（nil = 拔掉）。只記下最新值，由 flushPad 在每個畫面送出（合併，最高約 120 次 / 秒）。
    func setPad(_ state: PadState?, name: String?) {
        let normalized = state?.normalized()
        if normalized == padState, name == padName { return }
        padState = normalized
        padName = state == nil ? nil : name
        padDirty = true
    }

    /// 由 CADisplayLink 呼叫：有變動就送；沒變動則每秒送一次 keepalive；上一個請求還沒回來就等。
    func flushPad() {
        guard !padSending, connected else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if padDirty, padState == nil, !padGate.hostKnowsConnected { padDirty = false; return }   // 從來沒送過的手把不用通知拔掉
        guard padDirty || padGate.due(padState, now: now) else { return }
        padDirty = false
        let state = padState, name = padName
        padSending = true
        padGate.sent(state, now: now)
        Task { [weak self] in
            guard let self else { return }
            do {
                self.ingest(try await self.api.pad(id: 0, state.map { PadWire($0, name: name) } ?? .disconnect))
            } catch {
                if !self.handle(error) {
                    self.padGate.failed()
                    if state != nil { self.padDirty = true }
                }
            }
            self.padSending = false
        }
    }

    /// 除錯浮層的聲音那一行（沒開聲音就沒有）：位元率 + 緩衝；失敗時顯示原因
    func audioSummary() -> String {
        var mic = ""
        if micWanted { mic = "\n" + (micError.isEmpty ? String(format: NSLocalizedString("Mic: %d kbps", comment: ""), micKbps) : String(format: NSLocalizedString("Mic: %@", comment: ""), micError)) }
        guard audioWanted, hostHasAudio else { return mic }
        if !audioError.isEmpty, audioKbps == 0 { return "\n" + String(format: NSLocalizedString("Audio: %@", comment: ""), audioError) + mic }
        return "\n" + String(format: NSLocalizedString("Audio: %d kbps · buffer %d ms", comment: ""), audioKbps, audioBufferMs) + mic
    }

    /// 除錯浮層 / 面板用的一行：手把名稱 + 連線狀態 + 震動計數
    func padSummary() -> String {
        let pad: String
        if let name = padName {
            pad = String(format: NSLocalizedString("Controller: %@ (%@)", comment: ""), name, hostPads > 0 ? NSLocalizedString("connected to game", comment: "") : NSLocalizedString("connected", comment: ""))
        } else {
            pad = NSLocalizedString("Controller: none", comment: "")
        }
        return pad + " · " + String(format: NSLocalizedString("Haptics: %d", comment: ""), hapticsReceived)
    }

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
                    let t0 = nowMicros()
                    self.ingest(try await self.api.input("touch", events: batch))
                    self.debug.addTouchRTT(ms: (nowMicros() - t0) / 1000)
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
            let debug = self.debug
            assembler.onSample = { [weak self] sb in
                self?.onSample?(sb)
                counter.add()
                debug.addDisplay(ptsUs: Double(CMSampleBufferGetPresentationTimeStamp(sb).convertScale(1_000_000, method: .default).value))   // 顯示時間 = 送進顯示層的時候
            }
            assembler.onNeedKeyframe = { [weak self] in debug.addLate(); Task { @MainActor in self?.requestKeyframe() } }
            assembler.onFormat = { [weak self] fd in
                let dims = CMVideoFormatDescriptionGetPresentationDimensions(fd, usePixelAspectRatio: true, useCleanAperture: true)
                if dims.height > 0 { let a = Double(dims.width / dims.height); Task { @MainActor in self?.onAspect?(a) } }
                let raw = CMVideoFormatDescriptionGetDimensions(fd)
                let colour = H264.colourDescription(fd)
                Task { @MainActor in self?.streamSize = .init(w: Int(raw.width), h: Int(raw.height)); self?.decodedColour = colour }
            }
            let receiver = StreamReceiver(api: api, pins: pins)
            receiver.onBytes = { debug.addBytes($0) }
            receiver.onPacket = { debug.addPacket(key: $0.kind == .key); assembler.handle($0) }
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
                debug.addBytes(data.count); debug.addPacket(key: false)
                streamSize = .init(w: image.width, h: image.height)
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
