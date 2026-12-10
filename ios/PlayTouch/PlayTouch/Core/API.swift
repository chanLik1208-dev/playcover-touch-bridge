import Foundation

struct StreamSettings: Codable, Equatable {
    var fps: Int
    var width: Int
    var quality: Int
    var showTouches: Bool
    var codec: String   // "h264" | "hevc"（舊 host 沒有這個欄位時當作 h264）
    var bitrate: Int    // Mbit/s；0 = 自動（HEVC 20、H.264 25）。舊 host 沒有這個欄位時當作 0

    init(fps: Int, width: Int, quality: Int, showTouches: Bool, codec: String = "h264", bitrate: Int = 0) {
        self.fps = fps; self.width = width; self.quality = quality; self.showTouches = showTouches; self.codec = codec; self.bitrate = bitrate
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fps = try c.decode(Int.self, forKey: .fps)
        width = try c.decode(Int.self, forKey: .width)
        quality = try c.decode(Int.self, forKey: .quality)
        showTouches = try c.decode(Bool.self, forKey: .showTouches)
        codec = (try? c.decode(String.self, forKey: .codec)) ?? "h264"
        bitrate = (try? c.decode(Int.self, forKey: .bitrate)) ?? 0
    }
}

struct SettingsResponse: Decodable {
    var settings: StreamSettings
    var inject: String?
    var audio: Bool?     // host 有遊戲聲音輔助程式（舊 host 沒有這個欄位）
}

/// POST /input 的回覆（op = status / keepalive / touch / reset）
struct HostStatus: Decodable {
    var windowReady: Bool?
    var width: Double?
    var height: Double?
    var error: String?
    var keyboard: KeyboardState?   // 遊戲有文字框取得焦點時 active = true（舊 host 沒有這個欄位）
    var window: PixelSize?         // Mac 上遊戲視窗內容區的大小（點）；full 模式才有
    var drawable: PixelSize?       // 遊戲 Metal 畫布的像素大小（有人在看時才知道）
    var encoded: PixelSize?        // 編碼出來的影像大小
    var notice: String?            // host 的提示（例如改用 120Hz 虛擬螢幕）；noticeId 變了才是新的一則
    var noticeEn: String?
    var noticeId: Int?
    var haptics: [HapticEvent]?    // 遊戲在上次回覆之後發出的震動（只有請求帶 hap:true 才會有）
    var pads: Int?                 // 遊戲那邊目前有幾支虛擬手把
    var hapTotal: Int?             // 遊戲端累計記錄到的震動數
    var hapHooks: Int?             // 已掛上的觸覺 hook 數

    init() {}
    private enum K: String, CodingKey { case windowReady, width, height, error, keyboard, window, drawable, encoded, notice, noticeEn, noticeId, haptics, pads, hapTotal, hapHooks }
    // host 的 windowReady 是數字（0/1），也可能是布林；兩種都要收，否則整個回覆解析失敗、觸控永遠不送
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        if let b = try? c.decode(Bool.self, forKey: .windowReady) { windowReady = b }
        else if let n = try? c.decode(Int.self, forKey: .windowReady) { windowReady = n != 0 }
        width = try? c.decode(Double.self, forKey: .width)
        height = try? c.decode(Double.self, forKey: .height)
        error = try? c.decode(String.self, forKey: .error)
        keyboard = try? c.decode(KeyboardState.self, forKey: .keyboard)
        window = try? c.decode(PixelSize.self, forKey: .window)
        drawable = try? c.decode(PixelSize.self, forKey: .drawable)
        encoded = try? c.decode(PixelSize.self, forKey: .encoded)
        notice = try? c.decode(String.self, forKey: .notice)
        noticeEn = try? c.decode(String.self, forKey: .noticeEn)
        noticeId = try? c.decode(Int.self, forKey: .noticeId)
        haptics = try? c.decode([HapticEvent].self, forKey: .haptics)
        pads = try? c.decode(Int.self, forKey: .pads)
        hapTotal = try? c.decode(Int.self, forKey: .hapTotal)
        hapHooks = try? c.decode(Int.self, forKey: .hapHooks)
    }
}

enum APIError: LocalizedError {
    case pinMismatch
    case unauthorized
    case pairRejected       // daemon 不認得這個配對密碼（被重設了）
    case rateLimited        // daemon 的失敗登入鎖定
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .pinMismatch:
            return NSLocalizedString("The server certificate changed since the first connection. Forget the saved connection and scan the QR code again if you trust this host.", comment: "")
        case .unauthorized:
            return NSLocalizedString("The host rejected the token or address. Scan the latest QR code.", comment: "")
        case .pairRejected:
            return NSLocalizedString("The Mac no longer accepts this pairing. Scan the pairing QR code again.", comment: "")
        case .rateLimited:
            return NSLocalizedString("Too many failed attempts. Wait a minute and try again.", comment: "")
        case .http(let code, let message):
            return message.isEmpty ? "HTTP \(code)" : message
        case .badResponse:
            return NSLocalizedString("Unexpected reply from the host.", comment: "")
        }
    }

    /// 重試也沒用的錯誤
    var isFatal: Bool {
        switch self {
        case .pinMismatch, .unauthorized, .pairRejected: return true
        default: return false
        }
    }
}

/// host.py 的 HTTP 介面。所有請求都帶 X-PlayTouch-Token，不送 Origin（host.py 只接受沒有 Origin 或同源）。
final class PlayTouchAPI {
    let link: Link
    private let delegate: PinningDelegate
    private let session: URLSession
    /// 這支手機要不要播遊戲的震動：true 時 /input 請求帶 hap:true，host 才會附上 haptics（也才會在 Mac 端掛觸覺 hook）。
    nonisolated(unsafe) var wantsHaptics = false

    init(link: Link, pins: PinStore) {
        self.link = link
        delegate = PinningDelegate(endpoint: link.endpoint, pins: pins)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.httpMaximumConnectionsPerHost = 6
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func invalidate() { session.invalidateAndCancel() }

    private func request(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 8) -> URLRequest {
        var r = URLRequest(url: URL(string: path, relativeTo: link.baseURL)!.absoluteURL)
        r.httpMethod = method
        r.timeoutInterval = timeout
        r.setValue(link.token, forHTTPHeaderField: "X-PlayTouch-Token")
        if let body {
            r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    private func perform(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: r)
            guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
            return (data, http)
        } catch {
            if delegate.mismatch { throw APIError.pinMismatch }
            throw error
        }
    }

    private func check(_ data: Data, _ http: HTTPURLResponse) throws {
        guard !(200..<300).contains(http.statusCode) else { return }
        if http.statusCode == 403 { throw APIError.unauthorized }
        let message = (try? JSONDecoder().decode(HostStatus.self, from: data))?.error ?? ""
        throw APIError.http(http.statusCode, message)
    }

    func settings() async throws -> SettingsResponse {
        let (data, http) = try await perform(request("/settings"))
        try check(data, http)
        guard let value = try? JSONDecoder().decode(SettingsResponse.self, from: data) else { throw APIError.badResponse }
        return value
    }

    @discardableResult
    func postSettings(_ s: StreamSettings, auto: Bool = false) async throws -> StreamSettings {
        var body = try JSONEncoder().encode(s)
        if auto, var json = try JSONSerialization.jsonObject(with: body) as? [String: Any] {   // 自動調整的暫時值：host 套用但不存檔
            json["auto"] = true
            body = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, http) = try await perform(request("/settings", method: "POST", body: body))
        try check(data, http)
        struct Reply: Decodable { var settings: StreamSettings }
        guard let r = try? JSONDecoder().decode(Reply.self, from: data) else { throw APIError.badResponse }
        return r.settings
    }

    /// POST /input。op 為 touch / reset / status / keepalive。
    @discardableResult
    func input(_ op: String, events: [TouchEvent]? = nil) async throws -> HostStatus {
        struct Body: Encodable { var op: String; var events: [TouchEvent]?; var hap: Bool? }
        let (data, http) = try await perform(request("/input", method: "POST", body: try JSONEncoder().encode(Body(op: op, events: events, hap: wantsHaptics ? true : nil))))
        try check(data, http)
        return (try? JSONDecoder().decode(HostStatus.self, from: data)) ?? HostStatus()
    }

    /// POST /input，op = pad：iPhone 上的手把狀態（c = 0 為中斷）。回覆和其他 input 一樣可能帶 haptics。
    @discardableResult
    func pad(id: Int, _ state: PadWire) async throws -> HostStatus {
        struct Body: Encodable { var op = "pad"; var id: Int; var state: PadWire; var hap: Bool? }
        let (data, http) = try await perform(request("/input", method: "POST", body: try JSONEncoder().encode(Body(id: id, state: state, hap: wantsHaptics ? true : nil)), timeout: 3))
        try check(data, http)
        return (try? JSONDecoder().decode(HostStatus.self, from: data)) ?? HostStatus()
    }

    /// POST /input，op = text：套用到遊戲目前取得焦點的文字框。host 回 400 + error 時（例如沒有文字框）會丟出 APIError.http。
    @discardableResult
    func text(_ op: TextOp) async throws -> HostStatus {
        struct Body: Encodable { var op = "text"; var insert: String?; var backspace: Int?; var submit: Bool? }
        let body = Body(insert: op.insert, backspace: op.backspace, submit: op.submit)
        let (data, http) = try await perform(request("/input", method: "POST", body: try JSONEncoder().encode(body)))
        try check(data, http)
        return (try? JSONDecoder().decode(HostStatus.self, from: data)) ?? HostStatus()
    }

    /// POST /input，op = viewport：告訴 Mac 這支手機的畫面像素大小。minimal 模式的 host 會回 200 + ignored，不是錯誤。
    @discardableResult
    func viewport(_ v: ViewportSize) async throws -> HostStatus {
        struct Body: Encodable { var op = "viewport"; var w: Int; var h: Int }
        let (data, http) = try await perform(request("/input", method: "POST", body: try JSONEncoder().encode(Body(w: v.w, h: v.h))))
        try check(data, http)
        return (try? JSONDecoder().decode(HostStatus.self, from: data)) ?? HostStatus()
    }

    /// GET /ping：時鐘交換用。回覆的 nowUs 是遊戲的時鐘（和封包 pts 同一條），ptsBaseUs 是 pts = 0 時的時鐘讀數。
    func ping() async throws -> PingReply {
        let (data, http) = try await perform(request("/ping", timeout: 4))
        try check(data, http)
        guard let r = try? JSONDecoder().decode(PingReply.self, from: data) else { throw APIError.badResponse }
        return r
    }

    /// GET /stats 裡 game 那一段（Mac 端編碼器統計）；舊 host 沒有這個路徑就丟錯。
    func macStats() async throws -> MacStats? {
        struct Reply: Decodable { var game: MacStats? }
        let (data, http) = try await perform(request("/stats", timeout: 4))
        try check(data, http)
        return (try? JSONDecoder().decode(Reply.self, from: data))?.game
    }

    /// POST /stats：把手機端量到的數字交給 host，筆電可以用 GET /stats 一起看。
    func postStats(id: String, _ snapshot: DebugSnapshot) async {
        struct Body: Encodable { var id: String; var stats: DebugSnapshot }
        guard let body = try? JSONEncoder().encode(Body(id: id, stats: snapshot)) else { return }
        _ = try? await perform(request("/stats", method: "POST", body: body, timeout: 4))
    }

    func keyframe() async {
        _ = try? await perform(request("/keyframe", method: "POST", body: Data("{}".utf8)))
    }

    /// 極簡模式：JPEG long-poll。204 = 這 5 秒內沒有新畫面（回傳 nil）。
    func frame(after number: Int) async throws -> (data: Data, number: Int)? {
        let (data, http) = try await perform(request("/frame?after=\(number)", timeout: 8))
        if http.statusCode == 204 { return nil }
        try check(data, http)
        guard let n = http.value(forHTTPHeaderField: "X-Frame-Number").flatMap(Int.init) else { throw APIError.badResponse }
        return (data, n)
    }

    func streamRequest(path: String = "/stream") -> URLRequest { request(path, timeout: 15) }

    /// POST /mute：把 Mac 的輸出靜音（租約 15 秒，要定期再送；host 在租約過期、收到 off 或結束時還原）。
    @discardableResult
    func mute(_ on: Bool) async -> Bool {
        struct Body: Encodable { var on: Bool }
        guard let body = try? JSONEncoder().encode(Body(on: on)), let (data, http) = try? await perform(request("/mute", method: "POST", body: body, timeout: 4)) else { return false }
        _ = data
        return (200..<300).contains(http.statusCode)
    }
}
