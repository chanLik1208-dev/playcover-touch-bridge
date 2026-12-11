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
    private let panelScroll = UIScrollView()
    private let codecControl = UISegmentedControl(items: ["H.264", "HEVC"])
    private let codecCaption = UILabel()
    private var keyboard: RemoteKeyboard!
    private let keyboardButton = UIButton(type: .system)
    private var displayLink: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var exited = false
    private var settingCodec = false
    private let debugOverlay = DebugOverlay()
    private let debugButton = IconToggle()
    private var debugTimer: Timer?
    private let pad = GamepadBridge()                  // iPhone 接的手把 -> 遊戲
    private let haptics = HapticsPlayer()               // 遊戲的震動 -> 手機 / 手把
    private let hapticsButton = IconToggle()
    private let padLabel = UILabel()
    private static let hapticsKey = "playtouch.haptics"   // 預設開
    private let audioButton = IconToggle(), muteButton = IconToggle(), micButton = IconToggle()   // 聲音（預設開）/ Mac 靜音（預設關）
    private static let audioKey = "playtouch.audio", muteKey = "playtouch.muteMac", autoKey = "playtouch.autoQuality"
    private static let debugKey = "playtouch.debug"
    // 串流畫質：fps / 寬度 / 位元率三個選單（full 模式）
    private let fpsButton = UIButton(type: .system), widthButton = UIButton(type: .system), bitrateButton = UIButton(type: .system)
    private static let fpsChoices = [30, 60, 120]
    private static let widthChoices = [0, 960, 1280, 1600, 1920, 2560]   // 0 = 原生（手機螢幕寬度）
    private static let bitrateChoices = [0, 5, 10, 20, 30, 50]          // Mbit/s，0 = 自動
    private var settingStream = false
    // 浮動面板 / 除錯行可拖動，位置記在 UserDefaults
    private static let panelPosKey = "playtouch.panelPos", debugPosKey = "playtouch.debugPos"
    private var panelOrigin: CGPoint?       // 面板左上角（view 座標）；nil = 預設（把手右邊）
    private var debugInset: CGPoint?        // 除錯行：x = 距右邊、y = 距上邊；nil = 預設
    private var panelLeading: NSLayoutConstraint!, panelTop: NSLayoutConstraint!
    private var debugTrailing: NSLayoutConstraint!, debugTop: NSLayoutConstraint!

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
        surface.onTouchDown = { [weak self] in self?.collapsePanel() }   // 點面板外面 = 收起面板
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
        if panelLeading != nil {
            panelScroll.isScrollEnabled = panelScroll.contentSize.height > panelScroll.bounds.height + 1   // 放得下就不攔手勢，整個面板可拖
            applyPanelOrigin()
        }
        if debugTrailing != nil { applyDebugInset() }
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

    // 一次性的可關閉提示（host 改用 120Hz 虛擬螢幕時用）：點一下收起，否則 14 秒後自己消失
    private var toast: UILabel?
    private func showToast(_ text: String) {
        toast?.removeFromSuperview()
        let label = PaddedLabel()
        label.text = text
        label.font = .systemFont(ofSize: 13)
        label.textColor = .white
        label.numberOfLines = 0
        label.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        label.layer.cornerRadius = 12
        label.layer.masksToBounds = true
        label.isUserInteractionEnabled = true
        label.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(dismissToast)))
        label.accessibilityTraits = .button
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.8),
        ])
        toast = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 14) { [weak self, weak label] in if let label, label === self?.toast { self?.dismissToast() } }
    }
    @objc private func dismissToast() {
        guard let label = toast else { return }
        toast = nil
        UIView.animate(withDuration: 0.2, animations: { label.alpha = 0 }) { _ in label.removeFromSuperview() }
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
        session.onNotice = { [weak self] text in self?.showToast(text) }
        session.onMode = { [weak self] mode in
            guard let self else { return }
            video.showImages(mode == .minimal)
            codecControl.isEnabled = mode == .full && !settingCodec
            [fpsButton, widthButton, bitrateButton].forEach { $0.isEnabled = mode == .full && !self.settingStream }
            codecCaption.alpha = mode == .full ? 1 : 0.4
            if mode == .full { Task { await self.syncCodec() } }
        }
        session.onKeyboard = { [weak self] k in self?.keyboard.apply(k) }
        haptics.controllerEngine = { [weak self] in self?.pad.haptics() }
        session.onHaptics = { [weak self] events in self?.haptics.play(events) }
        session.hapticsEnabled = hapticsOn
        pad.onChange = { [weak self] state, name in self?.session.setPad(state, name: name) }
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

        // 設定頁用的控制項（影像編碼、fps / 寬度 / 位元率、手把與震動狀態）
        codecCaption.text = NSLocalizedString("Video codec", comment: "")
        codecControl.selectedSegmentIndex = 0
        codecControl.isEnabled = false
        codecControl.addAction(UIAction { [weak self] _ in self?.codecChanged() }, for: .valueChanged)
        if !VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { codecControl.setEnabled(false, forSegmentAt: 1) }
        padLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        padLabel.textColor = .lightGray
        padLabel.numberOfLines = 0
        for b in [fpsButton, widthButton, bitrateButton] {
            var c = UIButton.Configuration.tinted()
            c.buttonSize = .small
            c.baseForegroundColor = .white
            c.baseBackgroundColor = .white
            c.titleLineBreakMode = .byTruncatingTail
            b.configuration = c
            b.showsMenuAsPrimaryAction = true
            b.isEnabled = false
            b.widthAnchor.constraint(equalToConstant: 130).isActive = true
        }
        refreshStreamMenus(nil)

        // 面板上常用的小圖示（開關式的會依狀態變色 / 換圖示）
        hapticsButton.onTap = { [weak self] in self.map { $0.setHaptics(!$0.hapticsOn) } }
        audioButton.onTap = { [weak self] in self.map { $0.setAudio(!$0.audioOn) } }
        muteButton.onTap = { [weak self] in self.map { $0.setMuteMac(!$0.muteOn) } }
        micButton.onTap = { [weak self] in self.map { $0.session.setMic(!$0.session.micWanted) } }
        debugButton.onTap = { [weak self] in self.map { $0.setDebugLevel(($0.session.debugLevel + 1) % 3) } }
        session.onAudioState = { [weak self] in self?.refreshMicButton() }
        session.onAutoState = { [weak self] in self?.refreshStreamMenus(self?.session.settings) }
        setHaptics(hapticsOn)
        setAudio(audioOn)
        setMuteMac(muteOn)
        refreshMicButton()
        let releaseItem = IconToggle(symbol: "hand.raised.fill", text: NSLocalizedString("Release", comment: ""), label: NSLocalizedString("Release touches", comment: ""))
        releaseItem.onTap = { [weak self] in Task { await self?.session.releaseAll() }; self?.collapsePanel() }
        let reconnectItem = IconToggle(symbol: "arrow.clockwise", text: NSLocalizedString("Reconnect", comment: ""), label: NSLocalizedString("Reconnect", comment: ""))
        reconnectItem.onTap = { [weak self] in self?.reconnect(); self?.collapsePanel() }
        let settingsItem = IconToggle(symbol: "gearshape.fill", text: NSLocalizedString("Settings", comment: ""), label: NSLocalizedString("Settings", comment: ""))
        settingsItem.onTap = { [weak self] in self?.openSettings() }
        let iconRow = UIStackView(arrangedSubviews: [releaseItem, reconnectItem, audioButton, muteButton, micButton, hapticsButton, debugButton, settingsItem])
        iconRow.axis = .horizontal
        iconRow.spacing = 2
        iconRow.distribution = .fillEqually

        func textRow(_ title: String, destructive: Bool = false, _ action: @escaping () -> Void) -> UIButton {   // 做完事就收起面板
            var c = UIButton.Configuration.tinted()
            c.title = title
            c.baseForegroundColor = destructive ? .systemRed : .white
            c.baseBackgroundColor = destructive ? .systemRed : .white
            c.buttonSize = .small
            let b = UIButton(configuration: c)
            b.addAction(UIAction { [weak self] _ in action(); self?.collapsePanel() }, for: .touchUpInside)
            return b
        }
        var rows: [UIView] = [statusLabel, iconRow]
        if daemon != nil {   // 從遊戲庫進來：回遊戲庫（遊戲繼續跑）或結束遊戲
            let leaveRow = UIStackView(arrangedSubviews: [
                textRow(NSLocalizedString("Back to game library", comment: "")) { [weak self] in self?.leave(nil) },
                textRow(NSLocalizedString("End game", comment: ""), destructive: true) { [weak self] in self?.confirmEndGame() },
            ])
            leaveRow.axis = .horizontal
            leaveRow.spacing = 8
            leaveRow.distribution = .fillEqually
            rows.append(leaveRow)
        } else {
            rows.append(textRow(NSLocalizedString("Disconnect", comment: ""), destructive: true) { [weak self] in self?.leave(nil) })
        }
        let stack = UIStackView(arrangedSubviews: rows)
        stack.axis = .vertical
        stack.spacing = 8
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        // 面板太高（橫向 iPhone 的高度有限）就在裡面捲動，不會被切掉
        panelScroll.showsVerticalScrollIndicator = false
        panelScroll.alwaysBounceVertical = false
        panelScroll.delaysContentTouches = false
        panelScroll.translatesAutoresizingMaskIntoConstraints = false
        panelScroll.addSubview(stack)
        panel.addSubview(panelScroll)
        panelLeading = panel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 60)
        panelTop = panel.topAnchor.constraint(equalTo: view.topAnchor, constant: 6)
        if let a = UserDefaults.standard.array(forKey: Self.panelPosKey) as? [Double], a.count == 2 { panelOrigin = CGPoint(x: a[0], y: a[1]) }
        let panelPan = UIPanGestureRecognizer(target: self, action: #selector(panelPanned(_:)))
        panel.addGestureRecognizer(panelPan)   // 在面板任何地方拖都能移動（按鈕上一開始拖就會取消按鈕）；內容在捲動時由捲動優先
        let content = panelScroll.contentLayoutGuide, frame = panelScroll.frameLayoutGuide
        let fitContent = panelScroll.heightAnchor.constraint(equalTo: content.heightAnchor)
        fitContent.priority = .init(750)
        let preferredWidth = panelScroll.widthAnchor.constraint(equalToConstant: 372)
        preferredWidth.priority = .init(999)
        NSLayoutConstraint.activate([
            handle.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            handle.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            handle.widthAnchor.constraint(equalToConstant: 44), handle.heightAnchor.constraint(equalToConstant: 32),
            panelLeading, panelTop,
            panel.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, constant: -12),
            panel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -12),
            panelScroll.topAnchor.constraint(equalTo: panel.topAnchor, constant: 12),
            panelScroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -12),
            panelScroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),
            panelScroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -12),
            fitContent, preferredWidth,
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.widthAnchor.constraint(equalTo: frame.widthAnchor),
        ])
    }

    // MARK: 設定頁（影像編碼 / 串流畫質 / 手把狀態；內容多，可捲動）
    private lazy var settingsNav: UINavigationController = {
        func caption(_ s: String) -> UILabel {
            let l = UILabel()
            l.text = s
            l.font = .systemFont(ofSize: 13, weight: .semibold)
            l.textColor = .lightGray
            return l
        }
        func note(_ s: String) -> UILabel {
            let l = UILabel()
            l.text = s
            l.font = .systemFont(ofSize: 12)
            l.textColor = .gray
            l.numberOfLines = 0
            return l
        }
        func row(_ title: String, _ control: UIView) -> UIStackView {
            let l = UILabel()
            l.text = title
            l.font = .systemFont(ofSize: 15)
            l.textColor = .white
            let s = UIStackView(arrangedSubviews: [l, UIView(), control])
            s.axis = .horizontal
            s.alignment = .center
            return s
        }
        let vc = SettingsViewController(rows: [
            caption(NSLocalizedString("Video codec", comment: "")), codecControl,
            caption(NSLocalizedString("Stream quality", comment: "")),
            row(NSLocalizedString("Frame rate", comment: ""), fpsButton),
            row(NSLocalizedString("Width", comment: ""), widthButton),
            row(NSLocalizedString("Bitrate", comment: ""), bitrateButton),
            note(NSLocalizedString("For 120 fps, restart the game from the library with 120 fps selected.", comment: "")),
            note(NSLocalizedString("With Auto, width and bitrate follow the network.", comment: "")),
            caption(NSLocalizedString("Controller & haptics", comment: "")), padLabel,
        ])
        vc.title = NSLocalizedString("Settings", comment: "")
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .fullScreen
        return nav
    }()

    private func openSettings() {
        collapsePanel()
        padLabel.text = session.padSummary()
        guard presentedViewController == nil else { return }
        present(settingsNav, animated: true)
        Task { await syncCodec() }
    }

    // MARK: 除錯資訊（右上角；面板裡的按鈕在 關 / 一行 / 完整 之間切換，記在 UserDefaults）
    private func buildDebugOverlay() {
        debugOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(debugOverlay)
        debugTrailing = debugOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8)
        debugTop = debugOverlay.topAnchor.constraint(equalTo: view.topAnchor, constant: 6)
        if let a = UserDefaults.standard.array(forKey: Self.debugPosKey) as? [Double], a.count == 2 { debugInset = CGPoint(x: a[0], y: a[1]) }
        debugOverlay.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(debugPanned(_:))))
        NSLayoutConstraint.activate([
            debugTrailing, debugTop,
            debugOverlay.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
        ])
        setDebugLevel(min(2, max(0, UserDefaults.standard.integer(forKey: Self.debugKey))))
    }

    private func setDebugLevel(_ level: Int) {
        session.debugLevel = level
        UserDefaults.standard.set(level, forKey: Self.debugKey)
        let names = [NSLocalizedString("off", comment: ""), NSLocalizedString("one line", comment: ""), NSLocalizedString("full", comment: "")]
        debugButton.set(symbol: level == 2 ? "ladybug.fill" : "ladybug", on: level > 0,
                        text: level == 0 ? NSLocalizedString("Debug", comment: "") : names[level],
                        label: String(format: NSLocalizedString("Debug info: %@", comment: ""), names[level]))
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
        debugOverlay.text = DebugText.render(session.debugSnapshot(), mac: session.macStats, mode: level) + "\n" + session.padSummary() + session.autoSummary() + session.audioSummary()
    }

    // MARK: 震動（遊戲 -> 手機 / 手把）：預設開，記在 UserDefaults
    private var hapticsOn: Bool { UserDefaults.standard.object(forKey: Self.hapticsKey) as? Bool ?? true }

    private func setHaptics(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.hapticsKey)
        session.hapticsEnabled = on
        hapticsButton.set(symbol: on ? "iphone.radiowaves.left.and.right" : "iphone.slash", on: on, text: NSLocalizedString("Vibration", comment: ""),
                          label: NSLocalizedString(on ? "Vibration: on" : "Vibration: off", comment: ""))
    }

    // MARK: 遊戲聲音（Mac -> 手機，預設開）與 Mac 靜音（預設關）：記在 UserDefaults
    private var audioOn: Bool { UserDefaults.standard.object(forKey: Self.audioKey) as? Bool ?? true }
    private var muteOn: Bool { UserDefaults.standard.object(forKey: Self.muteKey) as? Bool ?? false }

    private func setAudio(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.audioKey)
        session.setAudio(on)
        audioButton.set(symbol: on ? "speaker.wave.2.fill" : "speaker.slash.fill", on: on, text: NSLocalizedString("Sound", comment: ""),
                        label: NSLocalizedString(on ? "Sound: on" : "Sound: off", comment: ""))
    }

    private func setMuteMac(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.muteKey)
        session.setMuteMac(on)
        muteButton.set(symbol: on ? "laptopcomputer.slash" : "laptopcomputer", on: on, text: NSLocalizedString("Mute Mac", comment: ""),
                       label: NSLocalizedString(on ? "Mute Mac: on" : "Mute Mac: off", comment: ""))
    }

    /// 麥克風：預設關、不記住；開了才會請求權限並把手機的聲音送進遊戲
    private func refreshMicButton() {
        let on = session.micWanted
        micButton.set(symbol: on ? "mic.fill" : "mic.slash.fill", on: on, text: NSLocalizedString("Mic", comment: ""),
                      label: NSLocalizedString(on ? "Microphone: on" : "Microphone: off", comment: ""))
    }

    private func togglePanel() {
        panel.isHidden.toggle()
        handle.alpha = panel.isHidden ? 0.35 : 0.9
        if !panel.isHidden {
            view.layoutIfNeeded()
            applyPanelOrigin()
            Task { await syncCodec() }
        }
    }

    /// 收回成小小的「•••」。
    private func collapsePanel() {
        guard !panel.isHidden else { return }
        panel.isHidden = true
        handle.alpha = 0.35
    }

    // MARK: 拖動（面板 / 除錯行），位置限制在畫面內並記住
    private func applyPanelOrigin() {
        let size = panel.bounds.size
        let o = panelOrigin ?? CGPoint(x: view.safeAreaInsets.left + 8 + 44 + 8, y: view.safeAreaInsets.top + 6)
        let x = max(0, min(o.x, view.bounds.width - size.width)), y = max(0, min(o.y, view.bounds.height - size.height))
        if panelLeading.constant != x { panelLeading.constant = x }
        if panelTop.constant != y { panelTop.constant = y }
    }

    @objc private func panelPanned(_ g: UIPanGestureRecognizer) {
        if g.state == .began { panelOrigin = panel.frame.origin }
        guard var o = panelOrigin else { return }
        let t = g.translation(in: view)
        o = CGPoint(x: panel.frame.origin.x + t.x, y: panel.frame.origin.y + t.y)
        g.setTranslation(.zero, in: view)
        panelOrigin = o
        applyPanelOrigin()
        view.layoutIfNeeded()
        panelOrigin = panel.frame.origin   // 夾在畫面內之後的位置
        if g.state == .ended || g.state == .cancelled, let p = panelOrigin {
            UserDefaults.standard.set([Double(p.x), Double(p.y)], forKey: Self.panelPosKey)
        }
    }

    private func applyDebugInset() {
        let size = debugOverlay.bounds.size
        let i = debugInset ?? CGPoint(x: view.safeAreaInsets.right + 8, y: view.safeAreaInsets.top + 6)
        let r = max(0, min(i.x, view.bounds.width - size.width)), t = max(0, min(i.y, view.bounds.height - size.height))
        if debugTrailing.constant != -r { debugTrailing.constant = -r }
        if debugTop.constant != t { debugTop.constant = t }
    }

    @objc private func debugPanned(_ g: UIPanGestureRecognizer) {
        let f = debugOverlay.frame
        let t = g.translation(in: view)
        g.setTranslation(.zero, in: view)
        debugInset = CGPoint(x: view.bounds.width - f.maxX - t.x, y: f.minY + t.y)
        applyDebugInset()
        view.layoutIfNeeded()
        let n = debugOverlay.frame
        debugInset = CGPoint(x: view.bounds.width - n.maxX, y: n.minY)
        if g.state == .ended || g.state == .cancelled, let p = debugInset {
            UserDefaults.standard.set([Double(p.x), Double(p.y)], forKey: Self.debugPosKey)
        }
    }

    // MARK: 串流畫質（fps / 寬度 / 位元率）
    private func refreshStreamMenus(_ s: StreamSettings?) {
        func title(_ v: Int, _ unit: String) -> String { v == 0 ? NSLocalizedString("Auto", comment: "") : "\(v) \(unit)" }
        let fps = s?.fps ?? 60, width = s?.width ?? 0, bitrate = s?.bitrate ?? 0
        let auto = session.autoOn
        func menu(_ button: UIButton, _ current: Int, _ choices: [Int], _ unit: String, _ set: @escaping (inout StreamSettings, Int) -> Void) {
            button.configuration?.title = title(current, unit)
            button.menu = UIMenu(children: choices.map { v in
                UIAction(title: title(v, unit), state: v == current ? .on : .off) { [weak self] _ in self?.changeStream { set(&$0, v) } }
            })
        }
        menu(fpsButton, fps, Self.fpsChoices, "fps") { $0.fps = $1 }
        // 遊戲只在啟動時讀螢幕幀率：Mac 是 60Hz 時，遊戲跑到一半才選 120 不會生效
        fpsButton.menu = UIMenu(title: NSLocalizedString("For 120 fps, restart the game from the library with 120 fps selected.", comment: ""), children: fpsButton.menu?.children ?? [])
        // 寬度 / 位元率：「自動」= 由自適應畫質控制（看網路狀況升降）；選任何固定值 = 手動，自動關掉
        func autoMenu(_ button: UIButton, _ current: Int, _ choices: [Int], _ unit: String, _ set: @escaping (inout StreamSettings, Int) -> Void) {
            button.configuration?.title = auto ? NSLocalizedString("Auto", comment: "") : title(current, unit)
            button.menu = UIMenu(children: choices.map { v in
                UIAction(title: title(v, unit), state: (v == 0 ? auto : (!auto && v == current)) ? .on : .off) { [weak self] _ in
                    guard let self else { return }
                    self.session.setAuto(false)   // 再選一次「自動」= 從頭開始
                    if v == 0 { self.session.setAuto(true) }
                    self.changeStream { if v == 0 { $0.bitrate = 0; $0.width = 0 } else { set(&$0, v) } }
                    UserDefaults.standard.set(v == 0, forKey: Self.autoKey)
                    self.refreshStreamMenus(self.session.settings)
                }
            })
        }
        autoMenu(widthButton, width, Self.widthChoices, "px") { $0.width = $1 }
        autoMenu(bitrateButton, bitrate, Self.bitrateChoices, "Mbps") { $0.bitrate = $1 }
    }

    private func changeStream(_ edit: (inout StreamSettings) -> Void) {
        guard var s = session.settings else { return }
        let before = s
        edit(&s)
        guard s != before else { return }
        settingStream = true
        [fpsButton, widthButton, bitrateButton].forEach { $0.isEnabled = false }
        Task {
            do { try await session.apply(s) } catch { statusLabel.text = error.localizedDescription }
            settingStream = false
            refreshStreamMenus(session.settings)
            [fpsButton, widthButton, bitrateButton].forEach { $0.isEnabled = session.mode == .full }
            collapsePanel()
        }
    }

    // MARK: codec
    private func syncCodec() async {
        guard let s = try? await session.refreshSettings() else { return }
        // 自適應畫質預設開；但第一次（沒記錄）若 host 上留著舊版手動選的值就當作手動，不去動它
        if UserDefaults.standard.object(forKey: Self.autoKey) == nil {
            UserDefaults.standard.set(s.bitrate == 0 && [0, 2560].contains(s.width), forKey: Self.autoKey)
        }
        session.setAuto(UserDefaults.standard.bool(forKey: Self.autoKey))
        codecControl.selectedSegmentIndex = s.codec == "hevc" ? 1 : 0
        refreshStreamMenus(s)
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
            collapsePanel()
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
        pad.start()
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
        pad.stop()
        displayLink?.invalidate()
        displayLink = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    @objc private func tick() {
        session.flushTouches()
        session.flushPad()
    }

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

private final class PaddedLabel: UILabel {
    private let inset = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: inset)) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + inset.left + inset.right, height: s.height + inset.top + inset.bottom)
    }
    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines n: Int) -> CGRect {
        let r = super.textRect(forBounds: bounds.inset(by: inset), limitedToNumberOfLines: n)
        return CGRect(x: r.origin.x - inset.left, y: r.origin.y - inset.top, width: r.width + inset.left + inset.right, height: r.height + inset.top + inset.bottom)
    }
}

/// 面板上的小圖示按鈕：圖示 + 一行小字；開 / 關用顏色和圖示區分。
private final class IconToggle: UIStackView {
    private let button = UIButton(type: .system)
    private let caption = UILabel()
    var onTap: (() -> Void)?

    init(symbol: String? = nil, text: String = "", label: String = "") {
        super.init(frame: .zero)
        axis = .vertical
        alignment = .fill
        spacing = 2
        button.heightAnchor.constraint(equalToConstant: 38).isActive = true
        button.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)
        caption.font = .systemFont(ofSize: 10)
        caption.textAlignment = .center
        caption.adjustsFontSizeToFitWidth = true
        caption.minimumScaleFactor = 0.7
        addArrangedSubview(button)
        addArrangedSubview(caption)
        if let symbol { set(symbol: symbol, on: true, text: text, label: label) }
    }
    required init(coder: NSCoder) { fatalError() }

    func set(symbol: String, on: Bool, text: String, label: String) {
        var c = UIButton.Configuration.tinted()
        c.image = UIImage(systemName: symbol) ?? UIImage(systemName: "questionmark.circle")
        c.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        c.cornerStyle = .medium
        c.baseForegroundColor = on ? .white : .systemGray
        c.baseBackgroundColor = on ? .white : .systemGray
        button.configuration = c
        button.accessibilityLabel = label
        caption.text = text
        caption.textColor = on ? .white : .systemGray
    }
}

/// 設定頁：把傳進來的列依序排進可捲動的直向清單。
private final class SettingsViewController: UIViewController {
    private let rows: [UIView]
    init(rows: [UIView]) {
        self.rows = rows
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(white: 0.09, alpha: 1)
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        let stack = UIStackView(arrangedSubviews: rows)
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        let margin: CGFloat = 20
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: margin),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -margin),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: margin),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -margin),
        ])
    }
}
