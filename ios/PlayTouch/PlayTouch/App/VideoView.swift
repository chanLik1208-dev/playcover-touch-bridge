import UIKit
import AVFoundation

/// 全螢幕影像：full 模式用 AVSampleBufferDisplayLayer，minimal 模式用一般 CALayer 顯示 JPEG。
/// 兩者都是 aspect-fit（letterbox）；`contentRect` 是畫面實際佔的區域，觸控要以它來換算座標。
final class VideoView: UIView {
    let displayLayer = AVSampleBufferDisplayLayer()
    let imageLayer = CALayer()
    /// 畫面寬高比（0 = 還不知道，先當作鋪滿）
    var aspect: Double = 0

    var contentRect: CGRect { aspect > 0 ? ContentRect.fit(aspect: aspect, in: bounds) : bounds }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.isHidden = true
        layer.addSublayer(displayLayer)
        layer.addSublayer(imageLayer)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    func showImages(_ on: Bool) {
        imageLayer.isHidden = !on
        displayLayer.isHidden = on
    }

    func setImage(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }
}

/// 多點觸控面：每個 UITouch 配一個穩定 id（0..9），座標以影像內容矩形正規化成 0..1。
final class TouchSurface: UIView {
    weak var session: PlaySession?
    var contentRect: () -> CGRect = { .zero }
    var onTouchDown: (() -> Void)?   // 任何觸控開始（用來收起浮動面板）；觸控照樣送給遊戲
    private var fingers = FingerTable<ObjectIdentifier>()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { fatalError() }

    func clear() { fingers.removeAll() }

    private func position(_ t: UITouch) -> (x: Double, y: Double) {
        ContentRect.normalize(t.location(in: self), in: contentRect())
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onTouchDown?()
        guard let session, session.acceptsTouches else { return }
        let rect = contentRect()
        for t in touches {
            // 黑邊上開始的觸控不算（避免誤碰遊戲邊緣）
            guard rect.contains(t.location(in: self)), let id = fingers.allocate(ObjectIdentifier(t)) else { continue }
            let p = position(t)
            session.touch(TouchEvent(id: id, phase: "down", x: p.x, y: p.y))
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let session else { return }
        for t in touches {
            guard let id = fingers.id(for: ObjectIdentifier(t)) else { continue }
            let p = position(t)
            session.touch(TouchEvent(id: id, phase: "move", x: p.x, y: p.y))
        }
    }

    private func finish(_ touches: Set<UITouch>, _ phase: String) {
        guard let session else { return }
        for t in touches {
            guard let id = fingers.release(ObjectIdentifier(t)) else { continue }
            let p = position(t)
            session.touch(TouchEvent(id: id, phase: phase, x: p.x, y: p.y))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, "up") }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, "cancel") }
}
