import Foundation
import Security
import CryptoKit

/// 憑證指紋（SHA-256）的儲存介面。App 用 Keychain 實作，測試用記憶體實作。
protocol PinStore: AnyObject {
    func pin(for endpoint: String) -> String?
    func setPin(_ fingerprint: String, for endpoint: String)
}

final class MemoryPinStore: PinStore {
    var pins: [String: String] = [:]
    func pin(for endpoint: String) -> String? { pins[endpoint] }
    func setPin(_ fingerprint: String, for endpoint: String) { pins[endpoint] = fingerprint }
}

enum Fingerprint {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 自簽憑證的 trust-on-first-use：第一次連線記住伺服器憑證的 SHA-256，之後必須完全相同。
/// 只處理 HTTPS 的伺服器信任挑戰；指紋不符時取消連線並把 `mismatch` 設為 true。
final class PinningDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate {
    let endpoint: String
    let pins: PinStore
    private let lock = NSLock()
    private var _mismatch = false
    var mismatch: Bool { lock.lock(); defer { lock.unlock() }; return _mismatch }
    /// 資料串流用：由 StreamReceiver 設定
    weak var dataSink: DataSink?
    var bodyStream: (@Sendable () -> InputStream?)?   // 串流上傳（麥克風）：URLSession 要新的 body stream 時呼叫

    init(endpoint: String, pins: PinStore) {
        self.endpoint = endpoint
        self.pins = pins
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler)
    }

    private func handle(_ challenge: URLAuthenticationChallenge,
                        _ completion: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completion(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            completion(.cancelAuthenticationChallenge, nil)
            return
        }
        let fingerprint = Fingerprint.sha256Hex(SecCertificateCopyData(leaf) as Data)
        if let pinned = pins.pin(for: endpoint) {
            if pinned == fingerprint {
                completion(.useCredential, URLCredential(trust: trust))
            } else {
                lock.lock(); _mismatch = true; lock.unlock()
                completion(.cancelAuthenticationChallenge, nil)
            }
        } else {
            pins.setPin(fingerprint, for: endpoint)   // 第一次：記住
            completion(.useCredential, URLCredential(trust: trust))
        }
    }

    // MARK: 串流資料轉發
    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        completionHandler(bodyStream?())
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        dataSink?.didReceive(response: response, task: dataTask)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        dataSink?.didReceive(data: data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        dataSink?.didComplete(task: task, error: error)
    }
}

protocol DataSink: AnyObject {
    func didReceive(response: URLResponse, task: URLSessionTask)
    func didReceive(data: Data, task: URLSessionTask)
    func didComplete(task: URLSessionTask, error: Error?)
}
