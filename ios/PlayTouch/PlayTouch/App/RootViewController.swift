import UIKit
import SwiftUI

/// 在「連線畫面」、「遊戲庫」和「遊玩畫面」之間切換。
final class RootViewController: UIViewController {
    private let pins = KeychainPinStore()
    private let model = ConnectModel()
    private var current: UIViewController?
    private var autoUnlocked = false
    private var library: LibraryModel?   // 解鎖配對後留在記憶體裡，從遊玩畫面回來不用再 Face ID
    private var fromLibrary = false

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var childForStatusBarHidden: UIViewController? { current }
    override var childForHomeIndicatorAutoHidden: UIViewController? { current }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { current }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        model.onConnect = { [weak self] text in self?.connect(text: text) }
        model.onScan = { [weak self] in self?.scan() }
        model.onUnlock = { [weak self] in self?.unlock() }
        model.onForget = { [weak self] in self?.forget() }
        model.onOpenLibrary = { [weak self] in self?.openLibrary() }
        showConnect()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 啟動時：配好對的 Mac 就用 Face ID 解鎖後進遊戲庫；否則有存過單一遊戲連線就解鎖後重新連線
        if !autoUnlocked {
            if model.hasPaired {
                autoUnlocked = true
                openLibrary()
            } else if model.hasSaved {
                autoUnlocked = true
                unlock()
            }
        }
    }

    private func swap(to vc: UIViewController) {
        let old = current
        addChild(vc)
        vc.view.frame = view.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(vc.view)
        vc.didMove(toParent: self)
        old?.willMove(toParent: nil)
        old?.view.removeFromSuperview()
        old?.removeFromParent()
        current = vc
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    private func showConnect(message: String? = nil) {
        model.hasSaved = LinkStore.hasSaved()
        model.hasPaired = PairStore.hasSaved()
        model.message = message
        model.busy = false
        swap(to: UIHostingController(rootView: ConnectView(model: model)))
    }

    private func unlock() {
        model.busy = true
        model.message = nil
        Task { @MainActor in
            do {
                let link = try await LinkStore.unlock(reason: NSLocalizedString("Unlock the saved connection to your Mac", comment: ""))
                play(link, save: false)
            } catch KeychainError.cancelled {
                model.busy = false
            } catch {
                model.busy = false
                model.message = error.localizedDescription
                if case KeychainError.noBiometry = error { LinkStore.forget(); model.hasSaved = false }
            }
        }
    }

    private func connect(text: String) {
        if let pair = PairLink.parse(text) {
            pairWith(pair)
            return
        }
        guard let link = Link.parse(text) else {
            model.message = NSLocalizedString("That is not a PlayTouch link. It should look like https://192.168.x.x:19470/#token", comment: "")
            return
        }
        play(link, save: true)
    }

    // MARK: 配對 / 遊戲庫
    /// 掃到（或貼上）daemon 的配對連結：先連一次確認密碼對、順便記住憑證，成功才存進 Keychain。
    private func pairWith(_ pair: PairLink) {
        model.busy = true
        model.message = nil
        // 使用者剛在 Mac 上掃到的 QR 就是信任的起點：舊的指紋（例如 Mac 換過憑證）不再作數。
        pins.remove(pair.endpoint)
        pins.remove("\(pair.host):\(Link.defaultPort)")
        let api = DaemonAPI(pair: pair, pins: pins)
        Task { @MainActor in
            do {
                _ = try await api.games()
                try PairStore.save(pair)
                showLibrary(api: api)
            } catch {
                api.invalidate()
                model.busy = false
                model.message = error.localizedDescription
            }
        }
    }

    private func openLibrary() {
        if let library {
            swap(to: UIHostingController(rootView: LibraryView(model: library)))
            Task { await library.refresh() }
            return
        }
        model.busy = true
        model.message = nil
        Task { @MainActor in
            do {
                let pair = try await PairStore.unlock(reason: NSLocalizedString("Unlock the saved pairing with your Mac", comment: ""))
                showLibrary(api: DaemonAPI(pair: pair, pins: pins))
            } catch KeychainError.cancelled {
                model.busy = false
            } catch {
                model.busy = false
                model.message = error.localizedDescription
                if case KeychainError.noBiometry = error { PairStore.forget(); model.hasPaired = false }
            }
        }
    }

    private func showLibrary(api: DaemonAPI, message: String? = nil) {
        let library = LibraryModel(api: api)
        library.message = message
        library.onPlay = { [weak self] link in self?.play(link, save: false, daemon: api, pair: api.pair) }
        library.onManual = { [weak self] in self?.showConnect() }
        library.onForget = { [weak self] in self?.forget() }
        self.library = library
        swap(to: UIHostingController(rootView: LibraryView(model: library)))
    }

    private func scan() {
        let s = ScannerViewController()
        s.modalPresentationStyle = .fullScreen
        s.accepts = { Link.parse($0) != nil || PairLink.parse($0) != nil }
        s.onCancel = { [weak self] in self?.dismiss(animated: true) }
        s.onResult = { [weak self] text in
            self?.dismiss(animated: true) { self?.connect(text: text) }
        }
        present(s, animated: true)
    }

    private func forget() {
        LinkStore.forget()
        PairStore.forget()
        pins.removeAll()
        library?.api.invalidate()
        library = nil
        showConnect()
        model.hasSaved = false
        model.hasPaired = false
        model.message = NSLocalizedString("Saved connection removed.", comment: "")
    }

    private func play(_ link: Link, save: Bool, daemon: DaemonAPI? = nil, pair: PairLink? = nil) {
        // 遊戲連線的憑證和 daemon 是同一張：配對時記住的指紋也用在遊戲的 port，不再另外「第一次信任」一次
        if let pair, link.host == pair.host, pins.pin(for: link.endpoint) == nil, let known = pins.pin(for: pair.endpoint) {
            pins.setPin(known, for: link.endpoint)
        }
        fromLibrary = daemon != nil
        let vc = PlayViewController(link: link, pins: pins, daemon: daemon)
        vc.onConnected = {
            guard save else { return }
            try? LinkStore.save(link)   // 第一次成功連上才存，打錯網址不會留下紀錄
        }
        vc.onExit = { [weak self] message in
            guard let self else { return }
            if fromLibrary, let library {
                library.message = message
                swap(to: UIHostingController(rootView: LibraryView(model: library)))
                Task { await library.refresh() }
            } else {
                showConnect(message: message)
            }
        }
        swap(to: vc)
    }
}
