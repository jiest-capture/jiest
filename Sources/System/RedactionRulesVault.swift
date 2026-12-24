import Combine
import CryptoKit
import Darwin
import Foundation

/// Encrypted local storage manager for user-defined custom redaction regex rules and sensitive keywords.
///
/// Security model:
/// - Plaintext rules & keywords are AES-256-GCM encrypted on disk (`0600`, excluded from backup) with AAD
///   binding envelope metadata (`version`, `keyID`, `backend`).
/// - The 256-bit encryption key lives exclusively in macOS Keychain via `RedactionVaultKeyStoring` and is
///   never retained in memory after decrypt/encrypt completes.
/// - Startup (`prepareAtStartup`) authenticates ONCE when an encrypted vault or legacy plaintext exists,
///   loading decrypted rules into `runtimePayload` so capture/editor redaction works without interrupting screenshots.
/// - Viewing or modifying rules in Preferences (`unlockForViewing` / `saveEditedPayload`) ALWAYS triggers fresh
///   Keychain / Touch ID verification, and `editorState` is strictly decoupled from `runtimePayload`.
@MainActor
public final class RedactionRulesVault: ObservableObject {
    public static let defaultFilename = "redaction-rules.vault"

    public let vaultFileURL: URL
    private let keyStore: any RedactionVaultKeyStoring
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    @Published public private(set) var runtimeState: RedactionVaultRuntimeState
    @Published public private(set) var runtimePayload: RedactionRulesPayload
    @Published public private(set) var editorState: RedactionVaultEditorState
    @Published public private(set) var isBusy: Bool = false

    private var activeStartupTask: Task<Result<RedactionRulesPayload, RedactionVaultError>, Never>?

    public var hasEncryptedVaultOnDisk: Bool {
        FileManager.default.fileExists(atPath: vaultFileURL.path)
    }

    public var currentBackendOnDisk: KeychainKeyBackend? {
        guard let envelope = try? readEnvelope() else { return nil }
        return envelope.backend
    }

    public init(
        vaultFileURL: URL? = nil,
        keyStore: (any RedactionVaultKeyStoring)? = nil,
        hasPendingLegacyPlaintext: Bool = false
    ) {
        if let vaultFileURL {
            self.vaultFileURL = vaultFileURL
        } else if UIRuntimeEnvironment.isUnitTestHost {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("jiest-redaction-vault-\(UUID().uuidString)", isDirectory: true)
            self.vaultFileURL = tempDir.appendingPathComponent(Self.defaultFilename)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let dir = appSupport.appendingPathComponent("Jiest", isDirectory: true)
            self.vaultFileURL = dir.appendingPathComponent(Self.defaultFilename)
        }

        if let keyStore {
            self.keyStore = keyStore
        } else if UIRuntimeEnvironment.isUnitTestHost {
            self.keyStore = InMemoryRedactionKeyStore()
        } else {
            self.keyStore = KeychainRedactionKeyStore()
        }

        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.sortedKeys]
        self.decoder = JSONDecoder()

        let hasVault = FileManager.default.fileExists(atPath: self.vaultFileURL.path)
        self.runtimePayload = .empty
        if hasVault || hasPendingLegacyPlaintext {
            self.runtimeState = .locked(hasLegacyPlaintext: !hasVault && hasPendingLegacyPlaintext)
            self.editorState = .locked
        } else {
            self.runtimeState = .empty
            self.editorState = .empty
        }
    }

    // MARK: - Startup Unlock & Runtime Access

    /// Called once on app launch (or when retrying after a cancelled startup prompt).
    /// Prompts Touch ID at most once if encrypted rules or legacy plaintext rules exist; silent no-op when empty.
    @discardableResult
    public func prepareAtStartup(
        preferencesStore: PreferencesStore? = nil
    ) async -> Result<RedactionRulesPayload, RedactionVaultError> {
        if let activeStartupTask {
            return await activeStartupTask.value
        }

        let task = Task<Result<RedactionRulesPayload, RedactionVaultError>, Never> { @MainActor in
            await self.performStartupUnlock(preferencesStore: preferencesStore)
        }
        activeStartupTask = task
        let result = await task.value
        activeStartupTask = nil
        return result
    }

    /// Returns active custom redaction rules for screenshot/editor scanning.
    /// Fails closed by throwing `.vaultLocked` (or the recorded error) whenever an encrypted vault exists
    /// but has not yet been unlocked for this session.
    public func requireRuntimePayload() throws -> RedactionRulesPayload {
        switch runtimeState {
        case .empty:
            return .empty
        case .loaded:
            return runtimePayload
        case .locked, .unlocking:
            throw RedactionVaultError.vaultLocked
        case .failed(let error):
            throw error == .authenticationCancelled ? RedactionVaultError.vaultLocked : error
        }
    }

    // MARK: - Preferences UI Viewing & Editing (Always Fresh Auth)

    /// Re-authenticates via Keychain + Touch ID and decrypts the vault from disk specifically for Preferences UI viewing.
    /// Does NOT reuse the in-memory `runtimePayload` without verification.
    @discardableResult
    public func unlockForViewing(
        preferencesStore: PreferencesStore? = nil
    ) async -> Result<RedactionRulesPayload, RedactionVaultError> {
        guard !isBusy else {
            return .failure(.authenticationFailed(L10n.tr("error.redaction_vault.busy")))
        }

        if !hasEncryptedVaultOnDisk {
            if let legacy = preferencesStore?.pendingLegacyRedactionPayload, !legacy.isEmpty {
                return await migrateLegacyPayload(legacy, preferencesStore: preferencesStore, unlockEditorAfter: true)
            }
            runtimePayload = .empty
            runtimeState = .empty
            editorState = .empty
            return .success(.empty)
        }

        isBusy = true
        editorState = .authenticating
        defer { isBusy = false }

        do {
            let envelope = try readEnvelope()
            let reason = L10n.tr("redaction_vault.auth_reason.view")
            let payload = try await decryptEnvelope(envelope, reason: reason)
            preferencesStore?.clearLegacyPlaintextRedactionPayload()
            runtimePayload = payload
            runtimeState = .loaded(backend: envelope.backend)
            editorState = .unlocked(payload, backend: envelope.backend)
            return .success(payload)
        } catch let error as RedactionVaultError {
            editorState = .error(error)
            return .failure(error)
        } catch {
            let mapped = RedactionVaultError.corruptedVault
            editorState = .error(mapped)
            return .failure(mapped)
        }
    }

    /// Immediately clears plaintext rules from Preferences UI state without affecting runtime redaction matching.
    public func lockEditor(preferencesStore: PreferencesStore? = nil) {
        let hasPendingLegacy = preferencesStore?.pendingLegacyRedactionPayload?.isEmpty == false
        if hasEncryptedVaultOnDisk || hasPendingLegacy {
            editorState = .locked
        } else {
            editorState = .empty
        }
    }

    /// Re-authenticates via Keychain + Touch ID on every modification, encrypts the updated payload with a fresh
    /// AES-GCM nonce, writes atomically (`0600`), and refreshes both runtime and editor state.
    @discardableResult
    public func saveEditedPayload(
        _ updated: RedactionRulesPayload,
        preferencesStore: PreferencesStore? = nil
    ) async -> Result<Void, RedactionVaultError> {
        guard !isBusy else {
            return .failure(.authenticationFailed(L10n.tr("error.redaction_vault.busy")))
        }

        isBusy = true
        defer { isBusy = false }

        let saveReason = L10n.tr("redaction_vault.auth_reason.modify")

        // Case 1: Vault already exists on disk.
        if hasEncryptedVaultOnDisk {
            do {
                let existingEnvelope = try readEnvelope()
                var keyData = try await keyStore.loadKey(
                    keyID: existingEnvelope.keyID,
                    backend: existingEnvelope.backend,
                    reason: saveReason
                )
                defer { zeroBytes(&keyData) }

                // If user removed the last rule and cleared all keywords, remove both vault file and Keychain key
                // AFTER verifying Touch ID via loadKey so empty state never nags on future launches.
                if updated.isEmpty {
                    try removeVaultFileIfPresent()
                    try? await keyStore.deleteKey(keyID: existingEnvelope.keyID, backend: existingEnvelope.backend)
                    preferencesStore?.clearLegacyPlaintextRedactionPayload()
                    runtimePayload = .empty
                    runtimeState = .empty
                    editorState = .empty
                    return .success(())
                }

                let newEnvelope = try encryptPayload(
                    updated,
                    keyData: keyData,
                    keyID: existingEnvelope.keyID,
                    backend: existingEnvelope.backend
                )
                try writeEnvelopeAtomically(newEnvelope)
                preferencesStore?.clearLegacyPlaintextRedactionPayload()
                runtimePayload = updated
                runtimeState = .loaded(backend: existingEnvelope.backend)
                editorState = .unlocked(updated, backend: existingEnvelope.backend)
                return .success(())
            } catch let error as RedactionVaultError {
                return .failure(error)
            } catch {
                return .failure(.persistenceFailed(error.localizedDescription))
            }
        }

        // Case 2: No vault on disk yet and payload is empty -> no-op.
        if updated.isEmpty {
            preferencesStore?.clearLegacyPlaintextRedactionPayload()
            runtimePayload = .empty
            runtimeState = .empty
            editorState = .empty
            return .success(())
        }

        // Case 3: First-ever encrypted vault creation.
        let keyID = UUID().uuidString
        var createdKeyData = Data()
        var createdBackend: KeychainKeyBackend?
        do {
            let createReason = L10n.tr("redaction_vault.auth_reason.create")
            let created = try await keyStore.createKey(keyID: keyID, reason: createReason)
            createdKeyData = created.keyData
            createdBackend = created.backend

            let envelope = try encryptPayload(
                updated,
                keyData: createdKeyData,
                keyID: keyID,
                backend: created.backend
            )
            try writeEnvelopeAtomically(envelope)
            zeroBytes(&createdKeyData)

            preferencesStore?.clearLegacyPlaintextRedactionPayload()
            runtimePayload = updated
            runtimeState = .loaded(backend: created.backend)
            editorState = .unlocked(updated, backend: created.backend)
            return .success(())
        } catch let error as RedactionVaultError {
            zeroBytes(&createdKeyData)
            if let createdBackend {
                try? await keyStore.deleteKey(keyID: keyID, backend: createdBackend)
            }
            return .failure(error)
        } catch {
            zeroBytes(&createdKeyData)
            if let createdBackend {
                try? await keyStore.deleteKey(keyID: keyID, backend: createdBackend)
            }
            return .failure(.persistenceFailed(error.localizedDescription))
        }
    }

    /// Recovery escape hatch when the Keychain key was externally deleted or the vault file is unreadable.
    /// Requires fresh Touch ID / password presence verification before removing the unreadable vault.
    @discardableResult
    public func resetUnreadableVault(
        preferencesStore: PreferencesStore? = nil
    ) async -> Result<Void, RedactionVaultError> {
        guard !isBusy else {
            return .failure(.authenticationFailed(L10n.tr("error.redaction_vault.busy")))
        }

        isBusy = true
        defer { isBusy = false }

        do {
            try await keyStore.verifyUserPresence(reason: L10n.tr("redaction_vault.auth_reason.reset"))
            if let envelope = try? readEnvelope() {
                try? await keyStore.deleteKey(keyID: envelope.keyID, backend: envelope.backend)
            }
            try removeVaultFileIfPresent()
            preferencesStore?.clearLegacyPlaintextRedactionPayload()
            runtimePayload = .empty
            runtimeState = .empty
            editorState = .empty
            return .success(())
        } catch let error as RedactionVaultError {
            return .failure(error)
        } catch {
            return .failure(.persistenceFailed(error.localizedDescription))
        }
    }

    // MARK: - Internal Implementation

    private func performStartupUnlock(
        preferencesStore: PreferencesStore?
    ) async -> Result<RedactionRulesPayload, RedactionVaultError> {
        if hasEncryptedVaultOnDisk {
            isBusy = true
            runtimeState = .unlocking
            defer { isBusy = false }

            do {
                let envelope = try readEnvelope()
                let reason = L10n.tr("redaction_vault.auth_reason.startup")
                let payload = try await decryptEnvelope(envelope, reason: reason)
                preferencesStore?.clearLegacyPlaintextRedactionPayload()
                runtimePayload = payload
                runtimeState = .loaded(backend: envelope.backend)
                // Viewing in Preferences still requires its own fresh Touch ID prompt.
                if case .unlocked = editorState {
                    editorState = .unlocked(payload, backend: envelope.backend)
                } else {
                    editorState = .locked
                }
                return .success(payload)
            } catch let error as RedactionVaultError {
                runtimePayload = .empty
                if error == .authenticationCancelled {
                    runtimeState = .locked(hasLegacyPlaintext: false)
                } else {
                    runtimeState = .failed(error)
                }
                return .failure(error)
            } catch {
                runtimePayload = .empty
                runtimeState = .failed(.corruptedVault)
                return .failure(.corruptedVault)
            }
        }

        if let legacy = preferencesStore?.pendingLegacyRedactionPayload, !legacy.isEmpty {
            return await migrateLegacyPayload(legacy, preferencesStore: preferencesStore, unlockEditorAfter: false)
        }

        runtimePayload = .empty
        runtimeState = .empty
        editorState = .empty
        return .success(.empty)
    }

    private func migrateLegacyPayload(
        _ legacy: RedactionRulesPayload,
        preferencesStore: PreferencesStore?,
        unlockEditorAfter: Bool
    ) async -> Result<RedactionRulesPayload, RedactionVaultError> {
        isBusy = true
        runtimeState = .unlocking
        if unlockEditorAfter {
            editorState = .authenticating
        }
        defer { isBusy = false }

        let keyID = UUID().uuidString
        var createdKeyData = Data()
        var createdBackend: KeychainKeyBackend?

        do {
            let reason = L10n.tr("redaction_vault.auth_reason.migrate")
            let created = try await keyStore.createKey(keyID: keyID, reason: reason)
            createdKeyData = created.keyData
            createdBackend = created.backend

            let envelope = try encryptPayload(
                legacy,
                keyData: createdKeyData,
                keyID: keyID,
                backend: created.backend
            )
            try writeEnvelopeAtomically(envelope)

            // Verify the persisted ciphertext round-trips cleanly BEFORE scrubbing legacy UserDefaults plaintext.
            let persistedEnvelope = try readEnvelope()
            let verifiedPayload = try decryptEnvelopeBytes(persistedEnvelope, keyData: createdKeyData)
            guard verifiedPayload == legacy else {
                throw RedactionVaultError.corruptedVault
            }
            zeroBytes(&createdKeyData)

            preferencesStore?.clearLegacyPlaintextRedactionPayload()
            runtimePayload = verifiedPayload
            runtimeState = .loaded(backend: created.backend)
            editorState = unlockEditorAfter ? .unlocked(verifiedPayload, backend: created.backend) : .locked
            return .success(verifiedPayload)
        } catch let error as RedactionVaultError {
            zeroBytes(&createdKeyData)
            if let createdBackend {
                try? removeVaultFileIfPresent()
                try? await keyStore.deleteKey(keyID: keyID, backend: createdBackend)
            }
            runtimePayload = .empty
            if error == .authenticationCancelled {
                runtimeState = .locked(hasLegacyPlaintext: true)
            } else {
                runtimeState = .failed(error)
            }
            editorState = unlockEditorAfter ? .error(error) : .locked
            return .failure(error)
        } catch {
            zeroBytes(&createdKeyData)
            if let createdBackend {
                try? removeVaultFileIfPresent()
                try? await keyStore.deleteKey(keyID: keyID, backend: createdBackend)
            }
            let mapped = RedactionVaultError.persistenceFailed(error.localizedDescription)
            runtimePayload = .empty
            runtimeState = .failed(mapped)
            editorState = unlockEditorAfter ? .error(mapped) : .locked
            return .failure(mapped)
        }
    }

    // MARK: - Crypto & Hardened Disk I/O

    private func encryptPayload(
        _ payload: RedactionRulesPayload,
        keyData: Data,
        keyID: String,
        backend: KeychainKeyBackend
    ) throws -> EncryptedRedactionVaultEnvelope {
        let plaintext = try encoder.encode(payload)
        let symmetricKey = SymmetricKey(data: keyData)
        let nonce = AES.GCM.Nonce()
        let placeholderEnvelope = EncryptedRedactionVaultEnvelope(
            version: EncryptedRedactionVaultEnvelope.currentVersion,
            keyID: keyID,
            backend: backend,
            nonceBase64: "",
            ciphertextBase64: "",
            tagBase64: ""
        )
        let sealed = try AES.GCM.seal(
            plaintext,
            using: symmetricKey,
            nonce: nonce,
            authenticating: placeholderEnvelope.authenticatedData()
        )
        return EncryptedRedactionVaultEnvelope(
            version: EncryptedRedactionVaultEnvelope.currentVersion,
            keyID: keyID,
            backend: backend,
            nonceBase64: Data(nonce).base64EncodedString(),
            ciphertextBase64: sealed.ciphertext.base64EncodedString(),
            tagBase64: sealed.tag.base64EncodedString()
        )
    }

    private func decryptEnvelope(
        _ envelope: EncryptedRedactionVaultEnvelope,
        reason: String
    ) async throws -> RedactionRulesPayload {
        var keyData = try await keyStore.loadKey(
            keyID: envelope.keyID,
            backend: envelope.backend,
            reason: reason
        )
        defer { zeroBytes(&keyData) }
        return try decryptEnvelopeBytes(envelope, keyData: keyData)
    }

    private func decryptEnvelopeBytes(
        _ envelope: EncryptedRedactionVaultEnvelope,
        keyData: Data
    ) throws -> RedactionRulesPayload {
        guard envelope.version == EncryptedRedactionVaultEnvelope.currentVersion,
              let nonceData = Data(base64Encoded: envelope.nonceBase64),
              let ciphertext = Data(base64Encoded: envelope.ciphertextBase64),
              let tag = Data(base64Encoded: envelope.tagBase64) else {
            throw RedactionVaultError.corruptedVault
        }

        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let symmetricKey = SymmetricKey(data: keyData)
            let plaintext = try AES.GCM.open(
                sealedBox,
                using: symmetricKey,
                authenticating: envelope.authenticatedData()
            )
            return try decoder.decode(RedactionRulesPayload.self, from: plaintext)
        } catch {
            throw RedactionVaultError.corruptedVault
        }
    }

    private func readEnvelope() throws -> EncryptedRedactionVaultEnvelope {
        let data: Data
        do {
            data = try Data(contentsOf: vaultFileURL)
        } catch {
            throw RedactionVaultError.corruptedVault
        }
        do {
            let envelope = try decoder.decode(EncryptedRedactionVaultEnvelope.self, from: data)
            guard envelope.version == EncryptedRedactionVaultEnvelope.currentVersion,
                  !envelope.keyID.isEmpty else {
                throw RedactionVaultError.corruptedVault
            }
            return envelope
        } catch {
            throw RedactionVaultError.corruptedVault
        }
    }

    private func writeEnvelopeAtomically(_ envelope: EncryptedRedactionVaultEnvelope) throws {
        let directoryURL = vaultFileURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        OCRRedactionGateway.hardenStorageLocation(directoryURL: directoryURL)

        let data = try encoder.encode(envelope)
        let tempURL = directoryURL.appendingPathComponent(".redaction-rules-\(UUID().uuidString).tmp")

        // Create temporary file directly with 0600 permissions so there is zero window of broader read access.
        let fd = tempURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        }
        guard fd >= 0 else {
            let errCode = errno
            throw RedactionVaultError.persistenceFailed(String(cString: strerror(errCode)))
        }

        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()

            var mutableTemp = tempURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableTemp.setResourceValues(values)

            let renameResult = tempURL.withUnsafeFileSystemRepresentation { src in
                vaultFileURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return Int32(-1) }
                    return Darwin.rename(src, dst)
                }
            }
            guard renameResult == 0 else {
                let errCode = errno
                throw RedactionVaultError.persistenceFailed(String(cString: strerror(errCode)))
            }
            OCRRedactionGateway.hardenStorageLocation(directoryURL: directoryURL, fileURLs: [vaultFileURL])
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    private func removeVaultFileIfPresent() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: vaultFileURL.path) {
            try fm.removeItem(at: vaultFileURL)
        }
    }

    private func zeroBytes(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.resetBytes(in: 0..<data.count)
    }
}
