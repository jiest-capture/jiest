import Foundation
import Security

/// Decrypted payload holding user-defined custom redaction regex rules and sensitive keywords.
/// Stored encrypted on disk inside the redaction vault and never persisted in plaintext `UserDefaults` or exports.
public struct RedactionRulesPayload: Sendable, Codable, Equatable {
    public var customRedactionRules: [CustomRedactionRule]
    public var customSensitiveKeywords: [String]

    public static let empty = RedactionRulesPayload()

    public var isEmpty: Bool {
        customRedactionRules.isEmpty && customSensitiveKeywords.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case customRedactionRules
        case customSensitiveKeywords
    }

    public init(
        customRedactionRules: [CustomRedactionRule] = [],
        customSensitiveKeywords: [String] = []
    ) {
        self.customRedactionRules = customRedactionRules
        self.customSensitiveKeywords = customSensitiveKeywords
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.customRedactionRules = try container.decodeIfPresent([CustomRedactionRule].self, forKey: .customRedactionRules) ?? []
        self.customSensitiveKeywords = try container.decodeIfPresent([String].self, forKey: .customSensitiveKeywords) ?? []
    }
}

/// Which macOS Keychain backend stores the 256-bit AES-GCM vault key.
public enum KeychainKeyBackend: String, Codable, Sendable, Equatable {
    /// Modern macOS Data Protection Keychain (`kSecUseDataProtectionKeychain: true`)
    /// with OS/Secure Enclave enforced `SecAccessControl(.userPresence)`.
    case dataProtection
    /// Legacy file-based login Keychain paired with fresh `LAContext` Touch ID / password verification.
    /// Used automatically when running ad-hoc or locally self-signed builds without a Provisioning Profile.
    case legacyFileBased

    public var displayName: String {
        switch self {
        case .dataProtection:
            return L10n.tr("preferences.privacy.vault.backend.data_protection")
        case .legacyFileBased:
            return L10n.tr("preferences.privacy.vault.backend.legacy_keychain")
        }
    }
}

/// Authenticated encrypted envelope written to disk (`0600`, excluded from backup).
public struct EncryptedRedactionVaultEnvelope: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let keyID: String
    public let backend: KeychainKeyBackend
    public let nonceBase64: String
    public let ciphertextBase64: String
    public let tagBase64: String

    public init(
        version: Int = EncryptedRedactionVaultEnvelope.currentVersion,
        keyID: String,
        backend: KeychainKeyBackend,
        nonceBase64: String,
        ciphertextBase64: String,
        tagBase64: String
    ) {
        self.version = version
        self.keyID = keyID
        self.backend = backend
        self.nonceBase64 = nonceBase64
        self.ciphertextBase64 = ciphertextBase64
        self.tagBase64 = tagBase64
    }

    /// Associated Authenticated Data (AAD) bound to the AES-GCM tag so envelope metadata cannot be tampered with.
    public func authenticatedData() -> Data {
        Data("jiest.redaction.vault.v\(version)|\(keyID)|\(backend.rawValue)".utf8)
    }
}

/// Error domain for encrypted redaction vault operations.
public enum RedactionVaultError: Error, LocalizedError, Sendable, Equatable {
    case authenticationCancelled
    case authenticationFailed(String)
    case keychainEntitlementUnavailable
    case keychainError(OSStatus)
    case keyNotFound
    case corruptedVault
    case vaultLocked
    case persistenceFailed(String)

    public var isRecoverableByReset: Bool {
        switch self {
        case .keyNotFound, .corruptedVault, .keychainEntitlementUnavailable:
            return true
        case .authenticationCancelled, .authenticationFailed, .keychainError, .vaultLocked, .persistenceFailed:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .authenticationCancelled:
            return L10n.tr("error.redaction_vault.auth_cancelled")
        case .authenticationFailed(let detail):
            return L10n.tr("error.redaction_vault.auth_failed", detail)
        case .keychainEntitlementUnavailable:
            return L10n.tr("error.redaction_vault.entitlement_unavailable")
        case .keychainError(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return L10n.tr("error.redaction_vault.keychain_message", status, message)
            }
            return L10n.tr("error.redaction_vault.keychain_status", status)
        case .keyNotFound:
            return L10n.tr("error.redaction_vault.key_not_found")
        case .corruptedVault:
            return L10n.tr("error.redaction_vault.corrupted")
        case .vaultLocked:
            return L10n.tr("error.redaction_vault.locked")
        case .persistenceFailed(let detail):
            return L10n.tr("error.redaction_vault.persistence_failed", detail)
        }
    }
}

/// Runtime loading state used by screenshot auto-redaction, Quick Preview, and Editor scanning.
public enum RedactionVaultRuntimeState: Equatable, Sendable {
    /// No encrypted vault exists on disk and no legacy plaintext rules await migration.
    case empty
    /// Encrypted vault (or unmigrated legacy plaintext) exists, but has not been unlocked for this session yet.
    case locked(hasLegacyPlaintext: Bool)
    /// Waiting for Touch ID / password authentication and decryption.
    case unlocking
    /// Rules are decrypted and cached in memory for background redaction during this session.
    case loaded(backend: KeychainKeyBackend)
    /// Startup/unlock encountered a Keychain or decryption failure.
    case failed(RedactionVaultError)

    public var needsUnlock: Bool {
        switch self {
        case .locked, .failed:
            return true
        case .empty, .unlocking, .loaded:
            return false
        }
    }
}

/// Viewing & editing state inside Preferences → Privacy (strictly decoupled from runtime cache).
public enum RedactionVaultEditorState: Equatable, Sendable {
    /// No rules exist yet; user may create the first rule (saving triggers Touch ID + key creation).
    case empty
    /// Encrypted rules exist; plaintext is hidden until fresh Touch ID verification succeeds.
    case locked
    /// Waiting for Touch ID / password verification.
    case authenticating
    /// Decrypted plaintext specifically for the active Preferences → Privacy visit.
    case unlocked(RedactionRulesPayload, backend: KeychainKeyBackend)
    /// Last unlock/read encountered an error.
    case error(RedactionVaultError)
}

/// Abstraction over macOS Keychain + biometric/password authentication for 256-bit vault keys.
/// Allows deterministic, prompt-free unit tests via `InMemoryRedactionKeyStore`.
public protocol RedactionVaultKeyStoring: Sendable {
    /// Verifies user presence (Touch ID / macOS login password), generates a fresh 256-bit key,
    /// stores it in the highest-tier Keychain backend available, and returns the key bytes + chosen backend.
    func createKey(keyID: String, reason: String) async throws -> (keyData: Data, backend: KeychainKeyBackend)

    /// Loads an existing 256-bit key from the specified Keychain backend, always enforcing fresh
    /// Touch ID / macOS login password verification with `reason`.
    func loadKey(keyID: String, backend: KeychainKeyBackend, reason: String) async throws -> Data

    /// Removes the stored key from the specified Keychain backend.
    func deleteKey(keyID: String, backend: KeychainKeyBackend) async throws

    /// Verifies user presence (Touch ID / macOS login password) without reading a key (used for guarded recovery reset).
    func verifyUserPresence(reason: String) async throws
}
