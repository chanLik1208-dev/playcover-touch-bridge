import Foundation
import CoreGraphics

/// 自適應畫面：告訴 Mac 這支手機的畫面有多大（像素），Mac 把遊戲視窗調成同樣的長寬比，畫面就不會有黑邊。
/// 計算規則和 index.html 的 `viewportPx` 完全一樣（兩邊用同一組測試向量）：
/// 以橫向順序（長邊在前）的裝置像素回報，單邊 200...8192，長寬比 1:3 ... 3:1；超出 8192 就等比縮小，其餘不合格回 nil（不送）。
struct ViewportSize: Codable, Equatable {
    var w: Int
    var h: Int
}

enum Viewport {
    static let minPixels = 200, maxPixels = 8192, maxAspect = 3.0

    /// `size` 是遊玩畫面的 bounds（點），`scale` 是它所在螢幕的 scale。安全區不扣（我們是全螢幕繪製）。
    static func pixels(size: CGSize, scale: CGFloat) -> ViewportSize? {
        var a = Double(max(size.width, size.height) * scale), b = Double(min(size.width, size.height) * scale)
        guard a > 0, b > 0, a.isFinite, b.isFinite else { return nil }
        let k = min(1, Double(maxPixels) / a)
        a = (a * k).rounded(); b = (b * k).rounded()
        guard a >= Double(minPixels), b >= Double(minPixels), a <= b * maxAspect else { return nil }
        return ViewportSize(w: Int(a), h: Int(b))
    }
}

/// host 回報的尺寸（status 的 window / drawable / encoded），只用來顯示在面板上。
struct PixelSize: Decodable, Equatable {
    var w: Int
    var h: Int
    var text: String { "\(w)×\(h)" }
}
