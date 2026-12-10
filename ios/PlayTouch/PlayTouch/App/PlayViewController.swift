import UIKit
import AVFoundation
import VideoToolbox

final class PlayViewController: UIViewController {
    var onConnected: (() -> Void)?
    var onExit: ((String?) -> Void)?

    private let session: PlaySession
    private let daemon: DaemonAPI?   // 從遊戲庫進來時才有：可以「結束遊戲」
    private let video = VideoView()
    private let surface = TouchSurface()
    private let handle = UIButton(type: .system)
    private let panel = UIView()
    private let statusLabel = UILabel()
    private let codecControl = UISegmentedControl(items: ["H.264", "HEVC"])
    private let codecCaption = UILabel()
    private var keyboard: RemoteKeyboard!
    private let keyboardButton = UIButton(type: .system)
    private var displayLink: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var exited = false
    private var settingCodec = false
    private let debugOverlay = DebugOverlay()
    private let debugButton = UIButton(type: .system)
    private var debugTimer: Timer?
    private static let debugKey = "playtouch.debug"

    init(link: Link, pins: PinStore, daemon: DaemonAPI? = nil) {
        self.daemon = daemon
        session = PlaySession(link: link, pins: pins)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    // 全螢幕、不顯示狀態列 / Home 指示條，邊緣系統手勢延後一次
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        video.frame = view.bounds
        video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(video)
        surface.frame = view.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.session = session
        surface.contentRect = { [weak self] in self?.video.contentRect ?? .zero }
        view.addSubview(surface)
        session.viewMetrics = { [weak self] in
            guard let self else { return (.zero, 1, .zero) }
            return (self.video.bounds.size, self.view.window?.screen.scale ?? UIScreen.main.scale, self.video.contentRect)
        }
        buildDebugOverlay()
        buildOverlay()
        buildKeyboard()
        wireSession()
    }

    // 自適應畫面：全螢幕繪製，所以用整個 view 的 bounds（不扣安全區）× 螢幕 scale，旋轉 / 大小改變時重新回報
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let scale = view.window?.screen.scale ?? view.traitCollection.displayScale
        session.setViewport(Viewport.pixels(size: view.bounds.size, scale: scale))
    }

    // MARK: 遠端鍵盤：遊戲的文字框取得焦點時自動叫出 iPhone 鍵盤（覆蓋在畫面上，預覽列在鍵盤上方）
    private func buildKeyboard() {
        keyboard = RemoteKeyboard(session: session)
        view.insertSubview(keyboard.field, at: 0)
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: "keyboard")
        cfg.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55)
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        keyboardButton.configuration = cfg
        keyboardButton.isHidden = true
        keyboardButton.accessibilityLabel = NSLocalizedString("Show keyboard", comment: "")
        keyboardButton.addAction(UIAction { [weak self] _ in self?.keyboard.reopen() }, for: .touchUpInside)
        keyboardButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(keyboardButton)
        NSLayoutConstraint.activate([
            keyboardButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            keyboardButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            keyboardButton.widthAnchor.constraint(equalToConstant: 52), keyboardButton.heightAnchor.constraint(equalToConstant: 40),
        ])
        keyboard.onReopenAvailable = { [weak self] available in self?.keyboardButton.isHidden = !available }
    }

    private func wireSession() {
        let renderer = video.displayLayer.sampleBufferRenderer
        let debug = session.debug
        session.onSample = { sb in
            if renderer.status == .failed { renderer.flush() }
            renderer.enqueue(sb)
            if renderer.status == .failed { debug.addDecoderError() }
        }
        session.isDisplayReady = {
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { debug.addDecoderError(); renderer.flush(); return false }
            return renderer.isReadyForMoreMediaData
        }
        session.onFlushVideo = { renderer.flush() }
        session.onImage = { [weak self] image in self?.video.setImage(image) }
        session.onAspect = { [weak self] a in self?.video.aspect = a }
        session.onStatus = { [weak self] text in self?.statusLabel.text = text }
        session.onMode = { [weak self] mode in
            guard let self else { return }
            video.showImages(mode == .minimal)
            codecControl.isEnabled = mode == .full && !settingCodec
            codecCaption.alpha = mode == .full ? 1 : 0.4
            if mode == .full { Task { await self.syncCodec() } }
        }
        session.onKeyboard = { [weak self] k in self?.keyboard.apply(k) }
        session.onClearFingers = { [weak self] in self?.surface.clear() }
        session.onConnected = { [weak self] in self?.onConnected?() }
        session.onFatal = { [weak self] message in self?.leave(message) }
    }

    // MARK: 小型浮動面板（fps / 重新連線 / 中斷）
    private func buildOverlay() {
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: "ellipsis")
        cfg.baseBackgroundColor = UIColor.black.withAlphaComponent(0.45)
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        handle.configuration = cfg
        handle.alpha = 0.35
        handle.accessibilityLabel = NSLocalizedString("Controls", comment: "")
        handle.addAction(UIAction { [weak self] _ in self?.togglePanel() }, for: .touchUpInside)
        handle.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(handle)

        panel.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        panel.layer.cornerRadius = 16
        panel.isHidden = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)

        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .white
        statusLabel.numberOfLines = 2
        statusLabel.text = NSLocalizedString("Connecting…", comment: "")
        statusLabel.widthAnchor.constraint(equalToConstant: 190).isActive = true

        codecCaption.text = NSLocalizedString("Video codec", comment: "")
        codecCaption.font = .systemFont(ofSize: 11)
        codecCaption.textColor = .lightGray
        codecControl.selectedSegmentIndex = 0
        codecControl.isEnabled = false
        codecControl.addAction(UIAction { [weak self] _ in self?.codecChanged() }, for: .valueChanged)
        if !VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { codecControl.setEnabled(false, forSegmentAt: 1) }

        func button(_ title: String, destructive: Bool = false, _ action: @escaping () -> Void) -> UIButton {
            var c = UIButton.Configuration.tinted()
            c.title = title
            c.baseForegroundColor = destructive ? .systemRed : .white
            c.baseBackgroundColor = destructive ? .systemRed : .white
            c.buttonSize = .small
            let b = UIButton(configuration: c)
            b.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return b
        }
        var rows: [UIView] = [
            statusLabel,
            button(NSLocalizedString("Release touches", comment: "")) { [weak self] in Task { await self?.session.releaseAll() } },
            button(NSLocalizedString("Reconnect", comment: "")) { [weak self] in self?.reconnect() },
            debugButton,
            codecCaption, codecControl,
        ]
        if daemon != nil {   // 從遊戲庫進來：回遊戲庫（遊戲繼續跑）或結束遊戲
            rows.append(button(NSLocalizedString("Back to game library", comment: "")) { [weak self] in self?.leave(nil) })
            rows.append(button(NSLocalizedString("End game", comment: ""), destructive: true) { [weak self] in self?.confirmEndGame() })
        } else {
            rows.append(button(NSLocalizedString("Disconnect", comment: ""), destructive: true) { [weak self] in self?.leave(nil) })
        }
        rows.append(button(NSLocalizedString("Hide", comment: "")) { [weak self] in self?.togglePanel() })
        let stack = UIStackView(arrangedSubviews: rows)
        stack.axis = .vertical
        stack.spacing = 8
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        NSLayoutConstraint.activate([
            handle.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            handle.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            handle.widthAnchor.constraint(equalToConstant: 44), handle.heightAnchor.constraint(equalToConstant: 32),
            panel.leadingAnchor.constraint(equalTo: handle.trailingAnchor, constant: 8),
            panel.topAnchor.constraint(equalTo: handle.topAnchor),
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -12),
        ])
    }

    // MARK: 除錯資訊（右上角；面板裡的按鈕在 關 / 一行 / 完整 之間切換，記在 UserDefaults）
    private func buildDebugOverlay() {
        debugOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(debugOverlay)
        NSLayoutConstraint.activate([
            debugOverlay.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            debugOverlay.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            debugOverlay.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 120),
        ])
        var cfg = UIButton.Configuration.tinted()
        cfg.buttonSize = .small
        cfg.baseForegroundColor = .white
        cfg.baseBackgroundColor = .white
        debugButton.configuration = cfg
        debugButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.setDebugLevel((self.session.debugLevel + 1) % 3)
        }, for: .touchUpInside)
        setDebugLevel(min(2, max(0, UserDefaults.standard.integer(forKey: Self.debugKey))))
    }

    private func setDebugLevel(_ level: Int) {
        session.debugLevel = level
        UserDefaults.standard.set(level, forKey: Self.debugKey)
        let names = [NSLocalizedString("off", comment: ""), NSLocalizedString("one line", comment: ""), NSLocalizedString("full", comment: "")]
        debugButton.configuration?.title = String(format: NSLocalizedString("Debug info: %@", comment: ""), names[level])
        debugOverlay.isHidden = level == 0
        debugTimer?.invalidate()
        debugTimer = nil
        guard level > 0 else { return }
        refreshDebug()
        debugTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refreshDebug() } }
    }

    private func refreshDebug() {
        let level = session.debugLevel
        guard level > 0 else { return }
        debugOverlay.text = DebugText.render(session.debugSnapshot(), mac: session.macStats, mode: level)
    }

    private func togglePanel() {
        panel.isHidden.toggle()
        handle.alpha = panel.isHidden ? 0.35 : 0.9
        if !panel.isHidden { Task { await syncCodec() } }
    }

    // MARK: codec
    private func syncCodec() async {
        guard let s = try? await session.refreshSettings() else { return }
        codecControl.selectedSegmentIndex = s.codec == "hevc" ? 1 : 0
    }

    private func codecChanged() {
        guard var s = session.settings else { return }
        let wanted = codecControl.selectedSegmentIndex == 1 ? "hevc" : "h264"
        guard wanted != s.codec else { return }
        s.codec = wanted
        settingCodec = true
        codecControl.isEnabled = false
        Task {
            do {
                try await session.apply(s)
            } catch {
                statusLabel.text = error.localizedDescription
                codecControl.selectedSegmentIndex = s.codec == "hevc" ? 0 : 1   // 還原
            }
            settingCodec = false
            codecControl.isEnabled = session.mode == .full
        }
    }

    // MARK: 連線
    private func reconnect() {
        Task {
            await session.pause()
            session.start()
        }
    }

    /// 結束遊戲：請 Mac 上的 daemon 停掉 host.py 並關掉遊戲，然後回遊戲庫。
    private func confirmEndGame() {
        let alert = UIAlertController(title: NSLocalizedString("End the game on the Mac?", comment: ""),
                                      message: NSLocalizedString("The game is closed on the Mac and unsaved progress may be lost.", comment: ""), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("End game", comment: ""), style: .destructive) { [weak self] _ in self?.endGame() })
        present(alert, animated: true)
    }

    private func endGame() {
        guard let daemon, !exited else { return }
        statusLabel.text = NSLocalizedString("Ending the game…", comment: "")
        Task {
            do {
                try await daemon.stop()
                leave(nil)
            } catch {
                statusLabel.text = error.localizedDescription   // 沒關成功就留在畫面上，讓使用者再試
            }
        }
    }

    private func leave(_ message: String?) {
        guard !exited else { return }
        exited = true
        Task {
            await session.shutdown()
            onExit?(message)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true   // 玩的時候不要自動鎖螢幕（等同網頁的 wake lock）
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.background() }
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.exited else { return }
                    self.session.start()
                }
            },
        ]
        session.start()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
        displayLink?.invalidate()
        displayLink = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    @objc private func tick() { session.flushTouches() }

    /// 進背景 / 被控制中心蓋住：放開所有觸控、通知 host、停掉串流（Mac 就不再編碼）。
    private func background() {
        let app = UIApplication.shared
        final class Box: @unchecked Sendable { var id = UIBackgroundTaskIdentifier.invalid }
        let box = Box()
        box.id = app.beginBackgroundTask { app.endBackgroundTask(box.id) }
        Task {
            await session.pause()
            if box.id != .invalid { app.endBackgroundTask(box.id) }
        }
    }
}
