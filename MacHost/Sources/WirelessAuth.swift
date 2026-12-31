import Foundation
import Security

enum WirelessAuth {
    static let userDefaultsKey = "wireless.authToken"
    private static let keychainService = "com.sidescreen.app.wireless"
    private static let keychainAccount = "pairing-token"
    // loadOrCreate/reset must not interleave their read, mint and persistence
    // with QR loading or another server start in this process. The lock is
    // recursive because migration and loadOrCreate call persist/load.
    private static let storageLock = NSRecursiveLock()

    static func generateToken() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    /// Test callers may supply an isolated defaults suite. Production callers use Keychain.
    /// Returns true when the token was persisted successfully.
    @discardableResult
    static func persist(_ token: Data, defaults: UserDefaults? = nil) -> Bool {
        storageLock.lock()
        defer { storageLock.unlock() }
        guard let defaults else {
            let query = keychainQuery()
            let attributes: [String: Any] = [kSecValueData as String: token]
            // Replace an existing credential in one Keychain operation rather
            // than deleting it first and potentially failing to add a new one.
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var item = query
                item[kSecValueData as String] = token
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(item as CFDictionary, nil)
            }
            guard status == errSecSuccess else {
                debugLog("Unable to persist wireless pairing token in Keychain (OSStatus=\(status))")
                return false
            }
            return true
        }
        defaults.set(token, forKey: userDefaultsKey)
        return true
    }

    /// Production migration reads the legacy defaults value once, then removes it.
    static func load(defaults: UserDefaults? = nil) -> Data? {
        storageLock.lock()
        defer { storageLock.unlock() }
        if let defaults {
            return defaults.data(forKey: userDefaultsKey)
        }
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           data.count == 32 {
            return data
        }

        guard let legacy = UserDefaults.standard.data(forKey: userDefaultsKey), legacy.count == 32 else {
            return nil
        }
        if persist(legacy) {
            UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        }
        return legacy
    }

    static func loadOrCreate(defaults: UserDefaults? = nil) -> Data {
        storageLock.lock()
        defer { storageLock.unlock() }
        if let existing = load(defaults: defaults), existing.count == 32 {
            return existing
        }
        let fresh = generateToken()
        persist(fresh, defaults: defaults)
        return fresh
    }

    /// A reset succeeds only when the newly minted token is stored. Never
    /// return the previous token as a successful reset after a Keychain error.
    static func reset(defaults: UserDefaults? = nil) -> Data? {
        storageLock.lock()
        defer { storageLock.unlock() }
        let fresh = generateToken()
        guard persist(fresh, defaults: defaults) else { return nil }
        if defaults == nil { UserDefaults.standard.removeObject(forKey: userDefaultsKey) }
        return fresh
    }

    static func validate(_ candidate: Data, expected: Data) -> Bool {
        guard candidate.count == expected.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<expected.count {
            diff |= candidate[i] ^ expected[i]
        }
        return diff == 0
    }

    private static func keychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
    }
}

/// The listener's credential and its admission generation. The server keeps
/// this value inside its session-state leaf lock. A handshake captures only
/// the generation; the token is compared against current state at admission,
/// never against an expected token captured before an asynchronous receive.
struct WirelessPairingAuthorization {
    struct Attempt {
        let generation: UInt64
    }

    private(set) var token: Data?
    private(set) var generation: UInt64 = 0

    mutating func replaceToken(_ token: Data?) {
        self.token = token
        invalidatePendingAttempts()
    }

    mutating func invalidatePendingAttempts() {
        generation &+= 1
    }

    func begin() -> Attempt? {
        guard token?.count == 32 else { return nil }
        return Attempt(generation: generation)
    }

    func accepts(_ candidate: Data, attempt: Attempt) -> Bool {
        guard attempt.generation == generation, let token, token.count == 32 else { return false }
        return WirelessAuth.validate(candidate, expected: token)
    }
}
