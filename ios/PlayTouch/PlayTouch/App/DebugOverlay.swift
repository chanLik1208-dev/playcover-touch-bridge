import UIKit

/// 除錯資訊浮層：等寬小字、半透明、可拖動（位置由 PlayViewController 記住）。
final class DebugOverlay: UILabel {
    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .monospacedSystemFont(ofSize: 9.5, weight: .regular)
        textColor = UIColor(red: 0.8, green: 1, blue: 0.93, alpha: 1)
        backgroundColor = UIColor.black.withAlphaComponent(0.5)
        numberOfLines = 0
        layer.cornerRadius = 6
        layer.masksToBounds = true
        isUserInteractionEnabled = true   // 可以拖動；只有文字框本身會接觸控
        isHidden = true
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: UIEdgeInsets(top: 3, left: 6, bottom: 3, right: 6))) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + 12, height: s.height + 6)
    }
}
