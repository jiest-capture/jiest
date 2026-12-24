import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Production macOS Keychain key store for the encrypted redaction rules vault.
///
/// Implements an adaptive dual-tier strategy:
/// - **Tier 1 (Data Protection Keychain)**: Preferred when the app bundle has valid Apple Developer
///   signing / provisioning entitlements (`kSecUseDataProtectionKeychain: true` + `SecAccessControl(.userPresence)`).
///   Touch ID / macOS login password verification is enforced directly by the OS Keychain daemon (`secd`).
/// - **Tier 2 (Legacy Login Keychain + `LAContext`)**: Automatic fallback when running ad-hoc (`-`)
///   or locally self-signed builds where Data Protection Keychain returns `errSecMissingEntitlement` (`-34018`).
///   Every key creation and key read requires fresh `LAContext` `.deviceOwnerAuthentication` verification
///   (`touchIDAuthenticationAllowableReuseDuration = 0`) before touching the Keychain.
public final class KeychainRedactionKeyStore: RedactionVaultKeyStoring, @unchecked Sendable {
    public static let defaultService = "com.jiest.app.redaction-vault"
    private static let keyLengthBytes = 32

    public let service: String
    private let queue: DispatchQueue

    public init(service: String = KeychainRedactionKeyStore.defaultService) {
        self.service = service
        self.queue = DispatchQueue(label: "com.jiest.redaction-vault.keychain", qos: .userInitiated)
    }

    public func createKey(keyID: String, reason: String) async throws -> (keyData: Data, backend: KeychainKeyBackend) {
        // SecItemAdd does not trigger Touch ID on its own, so verify user presence explicitly before creating a key.
        try await authenticateUserPresence(reason: reason)

        let symmetricKey = SymmetricKey(size: .bits256)
        let keyData = symmetricKey.withUnsafeBytes { Data($0) }
        let account = accountName(for: keyID)
        let serviceName = service

        return try await runOnKeychainQueue {
            if let dpStatus = Self.tryAddDataProtectionKey(
                keyData: keyData,
                service: serviceName,
                account: account
            ) {
                if dpStatus == errSecSuccess {
                    return (keyData: keyData, backend: .dataProtection)
                }
                if dpStatus != errSecMissingEntitlement && dpStatus != errSecUnimplemented && dpStatus != errSecParam {
                    throw RedactionVaultError.keychainError(dpStatus)
                }
                BSLog.system.info(
                    "Data Protection Keychain unavailable (status \(dpStatus)); falling back to legacy login Keychain with LAContext verification."
                )
            }

            let legacyStatus = Self.addLegacyKey(
                keyData: keyData,
                service: serviceName,
                account: account
            )
            guard legacyStatus == errSecSuccess else {
                throw RedactionVaultError.keychainError(legacyStatus)
            }
            return (keyData: keyData, backend: .legacyFileBased)
        }
    }

    public func loadKey(keyID: String, backend: KeychainKeyBackend, reason: String) async throws -> Data {
        let account = accountName(for: keyID)
        let serviceName = service

        switch backend {
        case .dataProtection:
            // Pass a fresh, un-evaluated LAContext so the Keychain daemon triggers Touch ID / password ONCE natively.
            return try await runOnKeychainQueue {
                let context = LAContext()
                context.localizedReason = reason
                context.touchIDAuthenticationAllowableReuseDuration = 0

                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: serviceName,
                    kSecAttrAccount as String: account,
                    kSecReturnData as String: kCFBooleanTrue as Any,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecUseDataProtectionKeychain as String: true,
                    kSecUseAuthenticationContext as String: context
                ]
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                return try Self.decodeKeychainLookupResult(status: status, item: item)
            }

        case .legacyFileBased:
            // Enforce fresh Touch ID / macOS login password verification before querying the login Keychain.
            try await authenticateUserPresence(reason: reason)
            return try await runOnKeychainQueue {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: serviceName,
                    kSecAttrAccount as String: account,
                    kSecReturnData as String: kCFBooleanTrue as Any,
                    kSecMatchLimit as String: kSecMatchLimitOne
                ]
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                return try Self.decodeKeychainLookupResult(status: status, item: item)
            }
        }
    }

    public func deleteKey(keyID: String, backend: KeychainKeyBackend) async throws {
        let account = accountName(for: keyID)
        let serviceName = service

        try await runOnKeychainQueue {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account
            ]
            if backend == .dataProtection {
                query[kSecUseDataProtectionKeychain as String] = true
            }
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                if status == errSecMissingEntitlement {
                    throw RedactionVaultError.keychainEntitlementUnavailable
                }
                throw RedactionVaultError.keychainError(status)
            }
        }
    }

    public func verifyUserPresence(reason: String) async throws {
        try await authenticateUserPresence(reason: reason)
    }

    // MARK: - Helpers

    private func accountName(for keyID: String) -> String {
        "redaction-vault-key.\(keyID)"
    }

    private func runOnKeychainQueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func authenticateUserPresence(reason: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let context = LAContext()
            context.touchIDAuthenticationAllowableReuseDuration = 0
            var policyError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
                let message = policyError?.localizedDescription
                    ?? L10n.tr("error.redaction_vault.biometry_unavailable")
                continuation.resume(throwing: RedactionVaultError.authenticationFailed(message))
                return
            }

            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
                if success {
                    continuation.resume()
                    return
                }
                if let laError = error as? LAError {
                    switch laError.code {
                    case .userCancel, .appCancel, .systemCancel:
                        continuation.resume(throwing: RedactionVaultError.authenticationCancelled)
                        return
                    default:
                        continuation.resume(throwing: RedactionVaultError.authenticationFailed(laError.localizedDescription))
                        return
                    }
                }
                let detail = error?.localizedDescription ?? L10n.tr("error.redaction_vault.auth_cancelled")
                continuation.resume(throwing: RedactionVaultError.authenticationFailed(detail))
            }
        }
    }

    private static func tryAddDataProtectionKey(
        keyData: Data,
        service: String,
        account: String
    ) -> OSStatus? {
        var accessError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .userPresence,
            &accessError
        ) else {
            return nil
        }

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: keyData,
            kSecAttrAccessControl as String: accessControl,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrLabel as String: "Jiest Redaction Rules Encryption Key"
        ]
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func addLegacyKey(
        keyData: Data,
        service: String,
        account: String
    ) -> OSStatus {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel as String: "Jiest Redaction Rules Encryption Key"
        ]
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func decodeKeychainLookupResult(status: OSStatus, item: CFTypeRef?) throws -> Data {
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, data.count == keyLengthBytes else {
                throw RedactionVaultError.corruptedVault
            }
            return data
        case errSecUserCanceled:
            throw RedactionVaultError.authenticationCancelled
        case errSecAuthFailed:
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "Authentication failed"
            throw RedactionVaultError.authenticationFailed(message)
        case errSecItemNotFound:
            throw RedactionVaultError.keyNotFound
        case errSecMissingEntitlement:
            throw RedactionVaultError.keychainEntitlementUnavailable
        default:
            throw RedactionVaultError.keychainError(status)
        }
    }
}

/// Deterministic, prompt-free in-memory key store for unit tests.
/// Tracks every authentication/Keychain call and supports injecting failures (cancel, missing key, entitlement fallback).
public actor InMemoryRedactionKeyStore: RedactionVaultKeyStoring {
    public struct AuthCallRecord: Sendable, Equatable {
        public enum Operation: String, Sendable, Equatable {
            case createKey
            case loadKey
            case verifyUserPresence
        }

        public let operation: Operation
        public let keyID: String?
        public let backend: KeychainKeyBackend?
        public let reason: String
    }

    private struct StoredEntry: Sendable {
        let keyData: Data
        let backend: KeychainKeyBackend
    }

    private var keys: [String: StoredEntry] = [:]
    public private(set) var authCalls: [AuthCallRecord] = []
    public private(set) var deletedKeyIDs: [String] = []

    /// Simulates whether Data Protection Keychain entitlements are available in this build.
    public var supportsDataProtectionKeychain: Bool
    /// When non-nil, the next authentication-requiring call throws this error.
    public var nextError: RedactionVaultError?
    /// When non-nil, every authentication-requiring call throws this error until cleared.
    public var persistentError: RedactionVaultError?
    /// When true, loading a `.dataProtection` key simulates `-34018` (`keychainEntitlementUnavailable`).
    public var simulateDataProtectionEntitlementMissingOnLoad: Bool = false

    public init(supportsDataProtectionKeychain: Bool = false) {
        self.supportsDataProtectionKeychain = supportsDataProtectionKeychain
    }

    public func setNextError(_ error: RedactionVaultError?) {
        self.nextError = error
    }

    public func setPersistentError(_ error: RedactionVaultError?) {
        self.persistentError = error
    }

    public func setSupportsDataProtectionKeychain(_ supported: Bool) {
        self.supportsDataProtectionKeychain = supported
    }

    public func setSimulateDataProtectionEntitlementMissingOnLoad(_ simulate: Bool) {
        self.simulateDataProtectionEntitlementMissingOnLoad = simulate
    }

    public func removeStoredKeyDirectly(keyID: String) {
        keys.removeValue(forKey: keyID)
    }

    public func storedKeyCount() -> Int {
        keys.count
    }

    public func createKey(keyID: String, reason: String) async throws -> (keyData: Data, backend: KeychainKeyBackend) {
        let backend: KeychainKeyBackend = supportsDataProtectionKeychain ? .dataProtection : .legacyFileBased
        authCalls.append(AuthCallRecord(operation: .createKey, keyID: keyID, backend: backend, reason: reason))
        try consumeInjectedError()

        let symmetricKey = SymmetricKey(size: .bits256)
        let keyData = symmetricKey.withUnsafeBytes { Data($0) }
        keys[keyID] = StoredEntry(keyData: keyData, backend: backend)
        return (keyData: keyData, backend: backend)
    }

    public func loadKey(keyID: String, backend: KeychainKeyBackend, reason: String) async throws -> Data {
        authCalls.append(AuthCallRecord(operation: .loadKey, keyID: keyID, backend: backend, reason: reason))
        try consumeInjectedError()
        if backend == .dataProtection && simulateDataProtectionEntitlementMissingOnLoad {
            throw RedactionVaultError.keychainEntitlementUnavailable
        }
        guard let entry = keys[keyID], entry.backend == backend else {
            throw RedactionVaultError.keyNotFound
        }
        return entry.keyData
    }

    public func deleteKey(keyID: String, backend: KeychainKeyBackend) async throws {
        deletedKeyIDs.append(keyID)
        if keys[keyID]?.backend == backend {
            keys.removeValue(forKey: keyID)
        }
    }

    public func verifyUserPresence(reason: String) async throws {
        authCalls.append(AuthCallRecord(operation: .verifyUserPresence, keyID: nil, backend: nil, reason: reason))
        try consumeInjectedError()
    }

    private func consumeInjectedError() throws {
        if let err = nextError {
            nextError = nil
            throw err
        }
        if let err = persistentError {
            throw err
        }
    }
}
