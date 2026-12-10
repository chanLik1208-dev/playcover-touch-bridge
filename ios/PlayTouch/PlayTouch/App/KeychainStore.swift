import Foundation
import Security
import LocalAuthentication

enum KeychainError: LocalizedError {
    case status(OSStatus)
    case noBiometry
    case cancelled
    var errorDescription: String? {
        switch self {
        case .status(let s): return String(format: NSLocalizedString("Keychain error (%d)", comment: ""), Int(s))
        case .noBiometry: return NSLocalizedString("Face ID is not available. The saved connection can no longer be unlocked; forget it and scan again.", comment: "")
        case .cancelled: return NSLocalizedString("Unlock cancelled", comment: "")
        }
    }
}

/// 憑證指紋（不是秘密，不需要生物辨識）：Keychain 一般項目，每個 host:port 一筆。
final class KeychainPinStore: PinStore {
    private let service = "local.playtouch.remote.pin"

    func pin(for endpoint: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: endpoint, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    func setPin(_ fingerprint: String, for endpoint: String) {
        remove(endpoint)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: endpoint, kSecValueData as String: Data(fingerprint.utf8),
                                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        SecItemAdd(q as CFDictionary, nil)
    }

    func remove(_ endpoint: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: endpoint] as CFDictionary)
    }

    func removeAll() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
}

/// 連線資訊（含 token）：Keychain 項目，存取控制為 .biometryCurrentSet（沒有生物辨識時退回 .userPresence）。
/// 臉部資料變動後項目會失效，這時要重新掃 QR。
enum LinkStore {
    private static let service = "local.playtouch.remote.link"
    private static let account = "saved"

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static var biometryAvailable: Bool {
        var e: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &e)
    }

    /// 不會跳出驗證畫面
    static func hasSaved() -> Bool {
        let ctx = LAContext()
        ctx.interactionNotAllowed = true
        var q = baseQuery
        q[kSecReturnAttributes as String] = true
        q[kSecUseAuthenticationContext as String] = ctx
        let s = SecItemCopyMatching(q as CFDictionary, nil)
        return s == errSecSuccess || s == errSecInteractionNotAllowed
    }

    static func save(_ link: Link) throws {
        forget()
        let flags: SecAccessControlCreateFlags = biometryAvailable ? .biometryCurrentSet : .userPresence
        var err: Unmanaged<CFError>?
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, flags, &err) else {
            throw KeychainError.status(errSecParam)
        }
        var q = baseQuery
        q[kSecValueData as String] = try JSONEncoder().encode(link)
        q[kSecAttrAccessControl as String] = ac
        let s = SecItemAdd(q as CFDictionary, nil)
        if s != errSecSuccess { throw KeychainError.status(s) }
    }

    /// 先用 LocalAuthentication 驗證（Face ID），再用同一個 context 讀 Keychain，只會問一次。
    static func unlock(reason: String) async throws -> Link {
        let ctx = LAContext()
        ctx.localizedCancelTitle = NSLocalizedString("Cancel", comment: "")
        let policy: LAPolicy = biometryAvailable ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        do {
            try await ctx.evaluatePolicy(policy, localizedReason: reason)
        } catch let e as LAError where e.code == .userCancel || e.code == .systemCancel || e.code == .appCancel {
            throw KeychainError.cancelled
        }
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecUseAuthenticationContext as String] = ctx
        var out: CFTypeRef?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        if s == errSecSuccess, let d = out as? Data, let link = try? JSONDecoder().decode(Link.self, from: d) { return link }
        if s == errSecItemNotFound || s == errSecAuthFailed { throw KeychainError.noBiometry }
        throw KeychainError.status(s)
    }

    static func forget() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}
