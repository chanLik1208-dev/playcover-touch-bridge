import GameController
import CoreHaptics

/// iPhone 上接的手把（MFi / Xbox / PS / Switch Pro）。讀 extendedGamepad，狀態一變就回報，連線 / 拔掉也會回報。
/// 沒有手把時完全閒置（只有兩個通知的觀察者）。
@MainActor
final class GamepadBridge {
    /// state = nil 表示沒有手把
    var onChange: ((PadState?, String?) -> Void)?
    private(set) var name: String?
    private var controller: GCController?
    private var observers: [NSObjectProtocol] = []
    private var hapticsEngine: CHHapticEngine?

    func start() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.adopt() } },
            nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.adopt() } },
        ]
        adopt()
    }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        detach()
        onChange?(nil, nil)
    }

    private func adopt() {
        let pick = GCController.controllers().first { $0.extendedGamepad != nil }
        if pick === controller { return }
        detach()
        controller = pick
        guard let pick, let pad = pick.extendedGamepad else { onChange?(nil, nil); return }
        name = pick.vendorName ?? pick.productCategory
        pad.valueChangedHandler = { [weak self] gamepad, _ in
            let state = Self.read(gamepad)
            MainActor.assumeIsolated { self?.onChange?(state, self?.name) }
        }
        onChange?(Self.read(pad), name)
    }

    private func detach() {
        controller?.extendedGamepad?.valueChangedHandler = nil
        controller = nil
        name = nil
        hapticsEngine?.stop(completionHandler: nil)
        hapticsEngine = nil
    }

    nonisolated static func read(_ g: GCExtendedGamepad) -> PadState {
        var s = PadState()
        s.set(.a, g.buttonA.isPressed); s.set(.b, g.buttonB.isPressed); s.set(.x, g.buttonX.isPressed); s.set(.y, g.buttonY.isPressed)
        s.set(.l1, g.leftShoulder.isPressed); s.set(.r1, g.rightShoulder.isPressed)
        s.set(.l3, g.leftThumbstickButton?.isPressed ?? false); s.set(.r3, g.rightThumbstickButton?.isPressed ?? false)
        s.set(.menu, g.buttonMenu.isPressed); s.set(.options, g.buttonOptions?.isPressed ?? false); s.set(.home, g.buttonHome?.isPressed ?? false)
        s.set(.up, g.dpad.up.isPressed); s.set(.down, g.dpad.down.isPressed); s.set(.left, g.dpad.left.isPressed); s.set(.right, g.dpad.right.isPressed)
        s.lt = Double(g.leftTrigger.value); s.rt = Double(g.rightTrigger.value)
        s.lx = Double(g.leftThumbstick.xAxis.value); s.ly = Double(g.leftThumbstick.yAxis.value)
        s.rx = Double(g.rightThumbstick.xAxis.value); s.ry = Double(g.rightThumbstick.yAxis.value)
        return s
    }

    /// 手把自己的觸覺引擎（沒有觸覺的手把回 nil）
    func haptics() -> CHHapticEngine? {
        if let hapticsEngine { return hapticsEngine }
        guard let engine = controller?.haptics?.createEngine(withLocality: .default) else { return nil }
        engine.stoppedHandler = { [weak self] _ in MainActor.assumeIsolated { self?.hapticsEngine = nil } }
        engine.resetHandler = { [weak engine] in try? engine?.start() }
        do { try engine.start() } catch { return nil }
        hapticsEngine = engine
        return engine
    }
}
