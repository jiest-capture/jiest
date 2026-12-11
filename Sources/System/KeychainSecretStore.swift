import Foundation
import Security

/// Error domain for S3-compatible cloud upload & Keychain secret operations.
public enum S3UploadError: Error, LocalizedError, Sendable, Equatable {
    case notConfigured(String)
    case invalidEndpointURL(String)
    case missingSecretAccessKey
    case invalidResponse
    case httpError(statusCode: Int, message: String)
    case keychainError(status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let field):
            return L10n.tr("error.s3.not_configured", field)
        case .invalidEndpointURL(let raw):
            return L10n.tr("error.s3.invalid_endpoint", raw)
        case .missingSecretAccessKey:
            return L10n.tr("error.s3.missing_secret")
        case .invalidResponse:
            return L10n.tr("error.s3.invalid_response")
        case .httpError(let statusCode, let message):
            if message.isEmpty {
                return L10n.tr("error.s3.http_error", statusCode)
            }
            return L10n.tr("error.s3.http_error_message", statusCode, message)
        case .keychainError(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return L10n.tr("error.s3.keychain_message", status, message)
            }
            return L10n.tr("error.s3.keychain_status", status)
        }
    }
}

/// Abstract secret storage protocol so unit tests can inject `InMemorySecretStore`
/// without triggering macOS Keychain prompts.
public protocol SecretStoring: Sendable {
    func saveSecret(_ secret: String, account: String) async throws
    func loadSecret(account: String) async throws -> String?
    func deleteSecret(account: String) async throws
}

/// Production macOS Keychain secret storage backed by `SecItem*` (`kSecClassGenericPassword`).
public struct KeychainSecretStore: SecretStoring {
    public let service: String

    public init(service: String = "com.jiest.app.s3") {
        self.service = service
    }

    public func saveSecret(_ secret: String, account: String) async throws {
        if secret.isEmpty {
            try await deleteSecret(account: account)
            return
        }

        let secretData = Data(secret.utf8)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let updateAttributes: [String: Any] = [
            kSecValueData as String: secretData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = secretData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw S3UploadError.keychainError(status: addStatus)
            }
            return
        }

        throw S3UploadError.keychainError(status: updateStatus)
    }

    public func loadSecret(account: String) async throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw S3UploadError.keychainError(status: status)
        }
        guard let data = item as? Data, let secret = String(data: data, encoding: .utf8) else {
            return nil
        }
        return secret
    }

    public func deleteSecret(account: String) async throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw S3UploadError.keychainError(status: status)
        }
    }
}

/// Actor-isolated in-memory secret store for deterministic, prompt-free unit tests.
public actor InMemorySecretStore: SecretStoring {
    private var storage: [String: String] = [:]

    public init(initialSecrets: [String: String] = [:]) {
        self.storage = initialSecrets
    }

    public func saveSecret(_ secret: String, account: String) async throws {
        if secret.isEmpty {
            storage.removeValue(forKey: account)
        } else {
            storage[account] = secret
        }
    }

    public func loadSecret(account: String) async throws -> String? {
        storage[account]
    }

    public func deleteSecret(account: String) async throws {
        storage.removeValue(forKey: account)
    }
}
