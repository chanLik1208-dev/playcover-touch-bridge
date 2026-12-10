import UIKit
import SwiftUI

/// 在「連線畫面」和「遊玩畫面」之間切換。
final class RootViewController: UIViewController {
    private let pins = KeychainPinStore()
    private let model = ConnectModel()
    private var current: UIViewController?
    private var autoUnlocked = false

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
        showConnect()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 啟動時：有存過連線就先用 Face ID 解鎖，再重新連線
        if !autoUnlocked && model.hasSaved {
            autoUnlocked = true
            unlock()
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
        guard let link = Link.parse(text) else {
            model.message = NSLocalizedString("That is not a PlayTouch link. It should look like https://192.168.x.x:19470/#token", comment: "")
            return
        }
        play(link, save: true)
    }

    private func scan() {
        let s = ScannerViewController()
        s.modalPresentationStyle = .fullScreen
        s.onCancel = { [weak self] in self?.dismiss(animated: true) }
        s.onResult = { [weak self] text in
            self?.dismiss(animated: true) { self?.connect(text: text) }
        }
        present(s, animated: true)
    }

    private func forget() {
        LinkStore.forget()
        pins.removeAll()
        model.hasSaved = false
        model.message = NSLocalizedString("Saved connection removed.", comment: "")
    }

    private func play(_ link: Link, save: Bool) {
        let vc = PlayViewController(link: link, pins: pins)
        vc.onConnected = {
            guard save else { return }
            try? LinkStore.save(link)   // 第一次成功連上才存，打錯網址不會留下紀錄
        }
        vc.onExit = { [weak self] message in self?.showConnect(message: message) }
        swap(to: vc)
    }
}
