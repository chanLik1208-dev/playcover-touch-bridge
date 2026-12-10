import Foundation

// daemon.py（Mac 上常駐、port 19469）的用戶端：配對連結、遊戲清單、啟動 / 結束遊戲。
// 只用 Foundation，所以 ios/tests 可以直接編譯、測試。

/// 配對 QR / 網址：`https://192.168.1.5:19469/#pair=<secret>`（secret 在 URL fragment，不會被送出去）。
struct PairLink: Codable, Equatable {
    var host: String
    var port: Int
    var secret: String

    static let defaultPort = 19469

    var endpoint: String { "\(host):\(port)" }
    var baseURL: URL {
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        c.port = port
        return c.url!
    }

    /// 和 `Link.parse` 互斥：host.py 的連結 fragment 是純 token，這裡一定是 `pair=...`。
    static func parse(_ text: String) -> PairLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "https",
              let host = comps.host, !host.isEmpty,
              let fragment = comps.fragment, fragment.hasPrefix("pair=") else { return nil }
        let secret = String(fragment.dropFirst("pair=".count))
        let port = comps.port ?? defaultPort
        guard Link.isValidToken(secret), (1...65535).contains(port) else { return nil }
        return PairLink(host: host, port: port, secret: secret)
    }

    /// daemon 給的 iconURL（`/icon/<id>`，也容許完整網址）。只接受同一台主機，pairing secret 不會被送去別處。
    func resolve(_ path: String) -> URL? {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "https", url.host == host, (url.port ?? 443) == port else { return nil }
        return url
    }
}

/// GET /games 的一筆。缺欄位時盡量給預設值，不讓整份清單解析失敗。
struct GameInfo: Decodable, Equatable, Identifiable {
    var bundleId: String
    var name: String
    var version: String
    var iconURL: String?
    var id: String { bundleId }

    private enum K: String, CodingKey { case bundleId, name, version, iconURL }
    init(bundleId: String, name: String, version: String = "", iconURL: String? = nil) {
        self.bundleId = bundleId; self.name = name; self.version = version; self.iconURL = iconURL
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        bundleId = try c.decode(String.self, forKey: .bundleId)
        name = (try? c.decode(String.self, forKey: .name)).flatMap { $0.isEmpty ? nil : $0 } ?? bundleId
        version = (try? c.decode(String.self, forKey: .version)) ?? ""
        iconURL = try? c.decode(String.self, forKey: .iconURL)
    }
}

/// GET /session、POST /start 的回覆。`{"running": false}` 時其他欄位都是 nil。
struct GameSession: Decodable, Equatable {
    var running: Bool
    var starting: Bool
    var bundleId: String?
    var name: String?
    var url: String?
    var token: String?
    var inject: String?
    var headless: Bool?
    var codec: String?
    var adopted: Bool?
    var reused: Bool?

    static let none = GameSession(running: false, starting: false)

    init(running: Bool, starting: Bool = false, bundleId: String? = nil, url: String? = nil, token: String? = nil, inject: String? = nil) {
        self.running = running; self.starting = starting; self.bundleId = bundleId; self.url = url; self.token = token; self.inject = inject
    }

    private enum K: String, CodingKey { case running, starting, bundleId, name, url, token, inject, headless, codec, adopted, reused }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        running = (try? c.decode(Bool.self, forKey: .running)) ?? false
        starting = (try? c.decode(Bool.self, forKey: .starting)) ?? false
        bundleId = try? c.decode(String.self, forKey: .bundleId)
        name = try? c.decode(String.self, forKey: .name)
        url = try? c.decode(String.self, forKey: .url)
        token = try? c.decode(String.self, forKey: .token)
        inject = try? c.decode(String.self, forKey: .inject)
        headless = try? c.decode(Bool.self, forKey: .headless)
        codec = try? c.decode(String.self, forKey: .codec)
        adopted = try? c.decode(Bool.self, forKey: .adopted)
        reused = try? c.decode(Bool.self, forKey: .reused)
    }

    /// 連到遊戲用的 Link（host.py 的網址）。沒在跑、或網址不合法時是 nil。
    var link: Link? {
        guard running, let url else { return nil }
        return Link.parse(url)
    }
}

/// POST /start 的選項。daemon 在 minimal 模式會忽略 headless / codec。
struct StartOptions: Codable, Equatable {
    var inject: String = "minimal"   // "minimal" | "full"
    var headless: Bool = true
    var codec: String = "h264"       // "h264" | "hevc"
    var fps: Int = 0                 // 0 = 沿用 Mac 上存的串流設定；60 | 120。120 在 60Hz 的 Mac 上要在遊戲啟動前就建好虛擬螢幕，所以得在啟動時選

    static let standard = StartOptions()

    init(inject: String = "minimal", headless: Bool = true, codec: String = "h264", fps: Int = 0) {
        self.inject = inject; self.headless = headless; self.codec = codec; self.fps = fps
    }

    /// 舊版存檔沒有 fps 欄位：缺的欄位用預設值，不要讓整份選項讀失敗。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inject = (try? c.decode(String.self, forKey: .inject)) ?? "minimal"
        headless = (try? c.decode(Bool.self, forKey: .headless)) ?? true
        codec = (try? c.decode(String.self, forKey: .codec)) ?? "h264"
        fps = (try? c.decode(Int.self, forKey: .fps)) ?? 0
    }

    /// 不認得的值換回預設（舊版存檔、被改過的 UserDefaults）
    func normalized() -> StartOptions {
        StartOptions(inject: ["minimal", "full"].contains(inject) ? inject : "minimal", headless: headless,
                     codec: ["h264", "hevc"].contains(codec) ? codec : "h264", fps: [0, 60, 120].contains(fps) ? fps : 0)
    }
}

/// 每個遊戲各自記住上次的選項（UserDefaults；不是秘密）。
final class GameOptionsStore {
    private let defaults: UserDefaults
    private let key = "gameOptions.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func load() -> [String: StartOptions] {
        guard let data = defaults.data(forKey: key), let value = try? JSONDecoder().decode([String: StartOptions].self, from: data) else { return [:] }
        return value
    }

    func options(for bundleId: String) -> StartOptions { load()[bundleId]?.normalized() ?? .standard }

    func save(_ options: StartOptions, for bundleId: String) {
        var all = load()
        all[bundleId] = options.normalized()
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }
}

/// daemon.py 的 HTTP 介面（和 PlayTouchAPI 同一套憑證 pin；每個請求帶 X-PlayTouch-Pair）。
final class DaemonAPI {
    let pair: PairLink
    private let delegate: PinningDelegate
    private let session: URLSession

    init(pair: PairLink, pins: PinStore) {
        self.pair = pair
        delegate = PinningDelegate(endpoint: pair.endpoint, pins: pins)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180   // POST /start 要等 host.py 準備好（第一次可能編譯、等遊戲視窗）
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func invalidate() { session.invalidateAndCancel() }

    private func request(_ url: URL, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 8) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.timeoutInterval = timeout
        r.setValue(pair.secret, forHTTPHeaderField: "X-PlayTouch-Pair")
        if let body {
            r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    private func path(_ p: String) -> URL { URL(string: p, relativeTo: pair.baseURL)!.absoluteURL }

    private func perform(_ r: URLRequest) async throws -> Data {
        let data: Data, http: HTTPURLResponse
        do {
            let (d, response) = try await session.data(for: r)
            guard let h = response as? HTTPURLResponse else { throw APIError.badResponse }
            data = d; http = h
        } catch {
            if delegate.mismatch { throw APIError.pinMismatch }
            throw error
        }
        if (200..<300).contains(http.statusCode) { return data }
        struct Failure: Decodable { var error: String? }
        let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error ?? ""
        switch http.statusCode {
        case 403: throw APIError.pairRejected
        case 429: throw APIError.rateLimited
        default: throw APIError.http(http.statusCode, message)
        }
    }

    func games() async throws -> [GameInfo] {
        let data = try await perform(request(path("/games")))
        guard let value = try? JSONDecoder().decode([GameInfo].self, from: data) else { throw APIError.badResponse }
        return value
    }

    func icon(_ game: GameInfo) async throws -> Data {
        guard let url = pair.resolve(game.iconURL ?? "/icon/" + game.bundleId) else { throw APIError.badResponse }
        return try await perform(request(url, timeout: 15))
    }

    func currentSession() async throws -> GameSession {
        let data = try await perform(request(path("/session")))
        guard let value = try? JSONDecoder().decode(GameSession.self, from: data) else { throw APIError.badResponse }
        return value
    }

    /// 啟動（或接回）遊戲。daemon 會先關掉別的遊戲；同一個遊戲、選項沒變就直接回現有的連線（reused）。
    func start(_ game: GameInfo, options: StartOptions, restart: Bool = false) async throws -> GameSession {
        struct Body: Encodable { var bundleId: String; var inject: String; var headless: Bool; var codec: String; var fps: Int; var restart: Bool }
        let o = options.normalized()
        let body = try JSONEncoder().encode(Body(bundleId: game.bundleId, inject: o.inject, headless: o.headless, codec: o.codec, fps: o.fps, restart: restart))
        let data = try await perform(request(path("/start"), method: "POST", body: body, timeout: 170))
        guard let value = try? JSONDecoder().decode(GameSession.self, from: data) else { throw APIError.badResponse }
        return value
    }

    /// 結束遊戲：停掉 host.py、關掉遊戲。
    func stop() async throws {
        _ = try await perform(request(path("/stop"), method: "POST", body: Data("{}".utf8), timeout: 40))
    }
}
