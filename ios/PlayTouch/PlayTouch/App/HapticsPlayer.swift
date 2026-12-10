import UIKit
import CoreHaptics

/// 把遊戲的震動事件（{kind, intensity, durationMs}）播在手機上；有接手把而且手把有觸覺時改播在手把上。
@MainActor
final class HapticsPlayer {
    private(set) var played = 0
    /// 手把的觸覺引擎（GamepadBridge.haptics）；回 nil 就播在手機上
    var controllerEngine: () -> CHHapticEngine? = { nil }

    private let light = UIImpactFeedbackGenerator(style: .light)
    private let medium = UIImpactFeedbackGenerator(style: .medium)
    private let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private let notification = UINotificationFeedbackGenerator()
    private let selection = UISelectionFeedbackGenerator()
    private var phoneEngine: CHHapticEngine?

    func play(_ events: [HapticEvent]) {
        // 一次最多播最後 8 個：卡住之後一口氣補一大串只會變成一陣亂震
        for e in events.suffix(8) {
            let intensity = min(1, max(0, e.intensity))
            if let engine = controllerEngine(), play(on: engine, e, intensity) { played += 1; continue }
            playOnPhone(e, intensity)
            played += 1
        }
    }

    private func playOnPhone(_ e: HapticEvent, _ intensity: Double) {
        switch e.kind {
        case "impact":
            let gen = intensity < 0.45 ? light : (intensity < 0.85 ? medium : heavy)
            gen.impactOccurred(intensity: max(0.1, intensity))
        case "success": notification.notificationOccurred(.success)
        case "warning": notification.notificationOccurred(.warning)
        case "error": notification.notificationOccurred(.error)
        case "selection": selection.selectionChanged()
        default:   // ch / pad：連續震動
            if CHHapticEngine.capabilitiesForHardware().supportsHaptics, playOnPhoneEngine(e, intensity) { return }
            medium.impactOccurred(intensity: max(0.1, intensity))
        }
    }

    private func playOnPhoneEngine(_ e: HapticEvent, _ intensity: Double) -> Bool {
        if phoneEngine == nil {
            guard let engine = try? CHHapticEngine() else { return false }
            engine.isAutoShutdownEnabled = true
            engine.stoppedHandler = { [weak self] _ in MainActor.assumeIsolated { self?.phoneEngine = nil } }
            engine.resetHandler = { [weak engine] in try? engine?.start() }
            guard (try? engine.start()) != nil else { return false }
            phoneEngine = engine
        }
        guard let engine = phoneEngine else { return false }
        return play(on: engine, e, intensity)
    }

    private func play(on engine: CHHapticEngine, _ e: HapticEvent, _ intensity: Double) -> Bool {
        let seconds = min(1.5, max(0.02, Double(e.durationMs) / 1000))
        let continuous = e.kind == "ch" || e.kind == "pad"
        let params = [CHHapticEventParameter(parameterID: .hapticIntensity, value: Float(max(0.1, intensity))),
                      CHHapticEventParameter(parameterID: .hapticSharpness, value: continuous ? 0.4 : 0.7)]
        let event = continuous && seconds >= 0.06
            ? CHHapticEvent(eventType: .hapticContinuous, parameters: params, relativeTime: 0, duration: seconds)
            : CHHapticEvent(eventType: .hapticTransient, parameters: params, relativeTime: 0)
        do {
            let player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            return false
        }
    }
}
