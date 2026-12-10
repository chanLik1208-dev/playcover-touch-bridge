import Foundation

/// host.py 印出 / QR 內的連線資訊：`https://192.168.1.5:19470/#<token>`（token 在 URL fragment）。
struct Link: Codable, Equatable {
    var scheme: String   // "http" | "https"
    var host: String
    var port: Int
    var token: String

    static let defaultPort = 19470

    var isSecure: Bool { scheme == "https" }
    /// 用來當作憑證指紋的鍵
    var endpoint: String { "\(host):\(port)" }
    var baseURL: URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.port = port
        return c.url!
    }

    /// 接受貼上的整段文字（前後空白、換行都可以）。token 必須在 `#` 後面。
    static func parse(_ text: String) -> Link? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty,
              let token = comps.fragment, isValidToken(token) else { return nil }
        let port = comps.port ?? defaultPort
        guard (1...65535).contains(port) else { return nil }
        return Link(scheme: scheme, host: host, port: port, token: token)
    }

    static func isValidToken(_ t: String) -> Bool {
        t.count >= 8 && t.count <= 256 && t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}
