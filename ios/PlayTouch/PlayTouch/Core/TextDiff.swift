import Foundation

/// POST /input 的 `text` 操作：{"op":"text","insert":"…","backspace":N,"submit":bool}。
/// 順序固定：先 backspace、再 insert、最後 submit。每個欄位的上限和 TouchBridge.m / host.py 一致。
struct TextOp: Codable, Equatable {
    var insert: String?
    var backspace: Int?
    var submit: Bool?

    static let limit = 512   // insert 的 UTF-16 單位數、backspace 次數

    init(insert: String? = nil, backspace: Int? = nil, submit: Bool? = nil) {
        self.insert = insert; self.backspace = backspace; self.submit = submit
    }
}

/// host 的 status.keyboard。secure 時 text 一律是空的（host 不會送）；這裡也不會把它印出來。
struct KeyboardState: Decodable, Equatable {
    var active: Bool
    var text: String
    var secure: Bool
    var keyboardType: Int
    var returnKeyType: Int

    static let inactive = KeyboardState(active: false, text: "", secure: false, keyboardType: 0, returnKeyType: 0)

    init(active: Bool, text: String, secure: Bool, keyboardType: Int, returnKeyType: Int) {
        self.active = active; self.text = text; self.secure = secure
        self.keyboardType = keyboardType; self.returnKeyType = returnKeyType
    }

    private enum K: String, CodingKey { case active, text, secure, keyboardType, returnKeyType }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        active = (try? c.decode(Bool.self, forKey: .active)) ?? false
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        secure = (try? c.decode(Bool.self, forKey: .secure)) ?? false
        keyboardType = (try? c.decode(Int.self, forKey: .keyboardType)) ?? 0
        returnKeyType = (try? c.decode(Int.self, forKey: .returnKeyType)) ?? 0
    }
}

enum TextDiff {
    /// 把欄位結尾從 `prev` 改成 `next` 所需的操作（和 index.html 的 kbDiff 一樣）：
    /// 共同的前綴（以字元為單位）保留，prev 剩下的字元各一次 backspace，next 剩下的整段 insert。
    /// 超過上限就切成多個操作；第一段 insert 併進最後一個 backspace。
    static func ops(from prev: String, to next: String) -> [TextOp] {
        let a = Array(prev), b = Array(next)
        var p = 0
        while p < a.count && p < b.count && a[p] == b[p] { p += 1 }
        var ops: [TextOp] = []
        var back = a.count - p
        while back > 0 {
            let n = min(back, TextOp.limit)
            ops.append(TextOp(backspace: n))
            back -= n
        }
        var chunks: [String] = []
        var chunk = ""
        var units = 0
        for ch in b[p...] {
            let u = String(ch).utf16.count
            if units > 0 && units + u > TextOp.limit { chunks.append(chunk); chunk = ""; units = 0 }
            chunk.append(ch)
            units += u
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        if !ops.isEmpty && !chunks.isEmpty { ops[ops.count - 1].insert = chunks.removeFirst() }
        for c in chunks { ops.append(TextOp(insert: c)) }
        return ops
    }

    /// 模擬 host 端套用：測試用。backspace 一次刪一個字元（和 UIKeyInput.deleteBackward 一樣）。
    static func apply(_ ops: [TextOp], to text: String) -> String {
        var chars = Array(text)
        for op in ops {
            if let n = op.backspace { chars.removeLast(min(n, chars.count)) }
            if let s = op.insert { chars.append(contentsOf: s) }
        }
        return String(chars)
    }
}
