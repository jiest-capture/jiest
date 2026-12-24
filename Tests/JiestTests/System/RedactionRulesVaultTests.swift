import Foundation
import XCTest
@testable import Jiest

@MainActor
final class RedactionRulesVaultTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiest-vault-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "com.jiest.tests.redaction_vault.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        tempDir = nil
        try await super.tearDown()
    }

    private func makeVaultURL(_ name: String = "redaction-rules.vault") -> URL {
        tempDir.appendingPathComponent("vault-dir", isDirectory: true).appendingPathComponent(name)
    }

    private func assertSuccess(
        _ result: Result<Void, RedactionVaultError>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if case .failure(let error) = result {
            XCTFail("Expected .success(()), got .failure(\(error))", file: file, line: line)
        }
    }

    private func assertFailure(
        _ result: Result<Void, RedactionVaultError>,
        equals expected: RedactionVaultError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch result {
        case .success:
            XCTFail("Expected .failure(\(expected)), got .success(())", file: file, line: line)
        case .failure(let actual):
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    func testEmptyVaultStartsSilentlyWithoutPromptingKeychain() async throws {
        let keyStore = InMemoryRedactionKeyStore()
        let vault = RedactionRulesVault(vaultFileURL: makeVaultURL(), keyStore: keyStore)

        XCTAssertEqual(vault.runtimeState, .empty)
        XCTAssertEqual(vault.editorState, .empty)
        XCTAssertEqual(try vault.requireRuntimePayload(), .empty)

        let result = await vault.prepareAtStartup()
        XCTAssertEqual(result, .success(.empty))
        let authCalls = await keyStore.authCalls
        XCTAssertTrue(authCalls.isEmpty, "Empty vault must not trigger Touch ID / Keychain prompts at startup")
    }

    func testEncryptedPersistenceHidesPlaintextHardensPermissionsAndDetectsTampering() async throws {
        let keyStore = InMemoryRedactionKeyStore(supportsDataProtectionKeychain: true)
        let vaultURL = makeVaultURL()
        let vault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)

        let rule = CustomRedactionRule(name: "TopSecretProject", pattern: #"ORION-\d{6}"#, isCaseInsensitive: false)
        let payload = RedactionRulesPayload(
            customRedactionRules: [rule],
            customSensitiveKeywords: ["SuperSecretCodename", "张三内部代号"]
        )

        let saveResult = await vault.saveEditedPayload(payload)
        assertSuccess(saveResult)
        XCTAssertEqual(vault.runtimeState, .loaded(backend: .dataProtection))
        XCTAssertEqual(vault.editorState, .unlocked(payload, backend: .dataProtection))

        // Verify disk file exists, contains ciphertext only, has 0600 permissions and excludes backup.
        let rawText = try String(contentsOf: vaultURL, encoding: .utf8)
        XCTAssertFalse(rawText.contains("TopSecretProject"))
        XCTAssertFalse(rawText.contains("ORION-"))
        XCTAssertFalse(rawText.contains("SuperSecretCodename"))
        XCTAssertFalse(rawText.contains("张三内部代号"))
        XCTAssertTrue(rawText.contains("\"dataProtection\""))

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: vaultURL.path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(fileMode, 0o600)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: vaultURL.deletingLastPathComponent().path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirMode, 0o700)

        let resourceValues = try vaultURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        // Tamper with AAD-authenticated `backend` metadata -> decryption MUST fail with .corruptedVault.
        let tamperedText = rawText.replacingOccurrences(of: "\"dataProtection\"", with: "\"legacyFileBased\"")
        let tamperedURL = makeVaultURL("tampered.vault")
        try tamperedText.write(to: tamperedURL, atomically: true, encoding: .utf8)
        let tamperedKeyStore = InMemoryRedactionKeyStore(supportsDataProtectionKeychain: false)
        let tamperedVault = RedactionRulesVault(vaultFileURL: tamperedURL, keyStore: tamperedKeyStore)
        let tamperedResult = await tamperedVault.prepareAtStartup()
        // Key does not exist under legacyFileBased -> fails closed.
        if case .success = tamperedResult {
            XCTFail("Tampered vault metadata must not decrypt")
        }

        // Tamper ciphertext directly with valid key -> AES-GCM tag mismatch -> .corruptedVault.
        let envelope = try JSONDecoder().decode(EncryptedRedactionVaultEnvelope.self, from: Data(rawText.utf8))
        var badCipher = try XCTUnwrap(Data(base64Encoded: envelope.ciphertextBase64))
        badCipher[0] ^= 0xFF
        let badEnvelope = EncryptedRedactionVaultEnvelope(
            version: envelope.version,
            keyID: envelope.keyID,
            backend: envelope.backend,
            nonceBase64: envelope.nonceBase64,
            ciphertextBase64: badCipher.base64EncodedString(),
            tagBase64: envelope.tagBase64
        )
        try JSONEncoder().encode(badEnvelope).write(to: vaultURL)

        let reopened = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        let corruptedResult = await reopened.prepareAtStartup()
        XCTAssertEqual(corruptedResult, .failure(.corruptedVault))
        XCTAssertEqual(reopened.runtimeState, .failed(.corruptedVault))
    }

    func testStartupUnlocksOnceIntoMemoryWhileEveryViewAndEditRequiresFreshAuth() async throws {
        let keyStore = InMemoryRedactionKeyStore(supportsDataProtectionKeychain: false)
        let vaultURL = makeVaultURL()
        let firstVault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)

        let initialPayload = RedactionRulesPayload(
            customRedactionRules: [.init(name: "Ticket", pattern: #"JIRA-\d+"#)],
            customSensitiveKeywords: ["ProjectMercury"]
        )
        let firstSave = await firstVault.saveEditedPayload(initialPayload)
        assertSuccess(firstSave)
        XCTAssertEqual(firstVault.runtimeState, .loaded(backend: .legacyFileBased))

        let callsAfterCreate = await keyStore.authCalls
        XCTAssertEqual(callsAfterCreate.map(\.operation), [.createKey])

        // Simulate cold app restart with the same encrypted file and Keychain store.
        let restartedVault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        XCTAssertEqual(restartedVault.runtimeState, .locked(hasLegacyPlaintext: false))
        XCTAssertEqual(restartedVault.editorState, .locked)
        XCTAssertThrowsError(try restartedVault.requireRuntimePayload()) { error in
            XCTAssertEqual(error as? RedactionVaultError, .vaultLocked)
        }

        // 1. Startup unlock reads Keychain ONCE and populates runtime memory, keeping editor LOCKED.
        let startupResult = await restartedVault.prepareAtStartup()
        XCTAssertEqual(startupResult, .success(initialPayload))
        XCTAssertEqual(restartedVault.runtimeState, .loaded(backend: .legacyFileBased))
        XCTAssertEqual(restartedVault.editorState, .locked)
        XCTAssertEqual(try restartedVault.requireRuntimePayload(), initialPayload)

        let callsAfterStartup = await keyStore.authCalls
        XCTAssertEqual(callsAfterStartup.count, 2)
        XCTAssertEqual(callsAfterStartup.last?.operation, .loadKey)

        // Repeated runtime reads during screenshots never prompt Keychain again.
        for _ in 0..<10 {
            XCTAssertEqual(try restartedVault.requireRuntimePayload(), initialPayload)
        }
        let callsAfterRuntimeReads = await keyStore.authCalls
        XCTAssertEqual(callsAfterRuntimeReads.count, 2)

        // 2. Opening Preferences → Privacy and clicking Unlock MUST trigger fresh Keychain auth.
        let viewResult = await restartedVault.unlockForViewing()
        XCTAssertEqual(viewResult, .success(initialPayload))
        XCTAssertEqual(restartedVault.editorState, .unlocked(initialPayload, backend: .legacyFileBased))
        let callsAfterView = await keyStore.authCalls
        XCTAssertEqual(callsAfterView.count, 3)
        XCTAssertEqual(callsAfterView.last?.operation, .loadKey)

        // 3. Modifying rules MUST trigger fresh Keychain auth again (zero key retention in memory).
        var updatedPayload = initialPayload
        updatedPayload.customSensitiveKeywords.append("InternalHost")
        let modifyResult = await restartedVault.saveEditedPayload(updatedPayload)
        assertSuccess(modifyResult)
        let callsAfterModify = await keyStore.authCalls
        XCTAssertEqual(callsAfterModify.count, 4)
        XCTAssertEqual(callsAfterModify.last?.operation, .loadKey)
        XCTAssertEqual(try restartedVault.requireRuntimePayload(), updatedPayload)

        // 4. Leaving Privacy tab re-locks editorState while keeping runtimePayload active for captures.
        restartedVault.lockEditor()
        XCTAssertEqual(restartedVault.editorState, .locked)
        XCTAssertEqual(try restartedVault.requireRuntimePayload(), updatedPayload)

        // 5. Re-entering Privacy tab to view triggers fresh auth again.
        let secondViewResult = await restartedVault.unlockForViewing()
        XCTAssertEqual(secondViewResult, .success(updatedPayload))
        let callsAfterSecondView = await keyStore.authCalls
        XCTAssertEqual(callsAfterSecondView.count, 5)

        // 6. Clearing last rule + keyword verifies Touch ID via loadKey, then removes file and deletes Keychain key.
        let clearResult = await restartedVault.saveEditedPayload(.empty)
        assertSuccess(clearResult)
        let callsAfterClear = await keyStore.authCalls
        XCTAssertEqual(callsAfterClear.count, 6)
        XCTAssertEqual(callsAfterClear.last?.operation, .loadKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultURL.path))
        let remainingKeys = await keyStore.storedKeyCount()
        XCTAssertEqual(remainingKeys, 0)
        XCTAssertEqual(restartedVault.runtimeState, .empty)
        XCTAssertEqual(restartedVault.editorState, .empty)
    }

    func testCancelledAuthPreservesStateAndFailsClosedAtStartup() async throws {
        let keyStore = InMemoryRedactionKeyStore()
        let vaultURL = makeVaultURL()
        let vault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        let original = RedactionRulesPayload(customSensitiveKeywords: ["SecretAlpha"])
        let saveOk = await vault.saveEditedPayload(original)
        assertSuccess(saveOk)

        // Cancel during modification -> disk and memory remain untouched.
        await keyStore.setNextError(.authenticationCancelled)
        let cancelledEdit = await vault.saveEditedPayload(RedactionRulesPayload(customSensitiveKeywords: ["Tampered"]))
        assertFailure(cancelledEdit, equals: .authenticationCancelled)
        XCTAssertEqual(try vault.requireRuntimePayload(), original)

        // Restart and cancel startup Touch ID -> fail closed (.locked).
        let restarted = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        await keyStore.setNextError(.authenticationCancelled)
        let cancelledStartup = await restarted.prepareAtStartup()
        XCTAssertEqual(cancelledStartup, .failure(.authenticationCancelled))
        XCTAssertEqual(restarted.runtimeState, .locked(hasLegacyPlaintext: false))
        XCTAssertThrowsError(try restarted.requireRuntimePayload()) { error in
            XCTAssertEqual(error as? RedactionVaultError, .vaultLocked)
        }

        // Subsequent retry succeeds and restores original payload.
        let retryResult = await restarted.prepareAtStartup()
        XCTAssertEqual(retryResult, .success(original))
        XCTAssertEqual(try restarted.requireRuntimePayload(), original)
    }

    func testCrashSafeLegacyMigrationFromUserDefaults() async throws {
        // Seed legacy UserDefaults JSON containing plaintext customRedactionRules and customSensitiveKeywords.
        let legacyRule = CustomRedactionRule(name: "LegacyOrder", pattern: #"ORD-\d+"#)
        let baseData = try JSONEncoder().encode(AppPreferences(defaultDelaySeconds: 7))
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        let legacyPayload = RedactionRulesPayload(
            customRedactionRules: [legacyRule],
            customSensitiveKeywords: ["LegacySecretWord"]
        )
        let legacyObj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyPayload)) as? [String: Any]
        )
        json["customRedactionRules"] = legacyObj["customRedactionRules"]
        json["customSensitiveKeywords"] = legacyObj["customSensitiveKeywords"]
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: PreferencesStore.defaultStorageKey)

        let store = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(store.pendingLegacyRedactionPayload, legacyPayload)

        // Updating an unrelated preference BEFORE migration succeeds must NOT lose legacy plaintext.
        store.update { $0.defaultDelaySeconds = 9 }
        let reloadedBeforeMigration = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloadedBeforeMigration.pendingLegacyRedactionPayload, legacyPayload)
        XCTAssertEqual(reloadedBeforeMigration.preferences.defaultDelaySeconds, 9)

        let keyStore = InMemoryRedactionKeyStore()
        let vaultURL = makeVaultURL()
        let vault = RedactionRulesVault(
            vaultFileURL: vaultURL,
            keyStore: keyStore,
            hasPendingLegacyPlaintext: store.pendingLegacyRedactionPayload != nil
        )
        XCTAssertEqual(vault.runtimeState, .locked(hasLegacyPlaintext: true))

        // Cancelling Touch ID during startup migration keeps legacy data intact and fails closed.
        await keyStore.setNextError(.authenticationCancelled)
        let cancelled = await vault.prepareAtStartup(preferencesStore: store)
        XCTAssertEqual(cancelled, .failure(.authenticationCancelled))
        XCTAssertEqual(store.pendingLegacyRedactionPayload, legacyPayload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultURL.path))

        // Succeeding migration encrypts to disk, loads runtime rules, and permanently scrubs UserDefaults.
        let migrated = await vault.prepareAtStartup(preferencesStore: store)
        XCTAssertEqual(migrated, .success(legacyPayload))
        XCTAssertNil(store.pendingLegacyRedactionPayload)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultURL.path))

        let rawUserDefaultsData = try XCTUnwrap(defaults.data(forKey: PreferencesStore.defaultStorageKey))
        let rawUserDefaultsText = String(decoding: rawUserDefaultsData, as: UTF8.self)
        XCTAssertFalse(rawUserDefaultsText.contains("LegacyOrder"))
        XCTAssertFalse(rawUserDefaultsText.contains("LegacySecretWord"))
        XCTAssertFalse(rawUserDefaultsText.contains("customRedactionRules"))
        XCTAssertFalse(rawUserDefaultsText.contains("customSensitiveKeywords"))
    }

    func testRecoveryResetRequiresPresenceVerificationAndClearsUnreadableVault() async throws {
        let keyStore = InMemoryRedactionKeyStore()
        let vaultURL = makeVaultURL()
        let vault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        _ = await vault.saveEditedPayload(RedactionRulesPayload(customSensitiveKeywords: ["Orphaned"]))

        // Simulate user manually deleting the key from Keychain Access.
        let envelope = try JSONDecoder().decode(EncryptedRedactionVaultEnvelope.self, from: Data(contentsOf: vaultURL))
        await keyStore.removeStoredKeyDirectly(keyID: envelope.keyID)

        let reopened = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        let viewResult = await reopened.unlockForViewing()
        XCTAssertEqual(viewResult, .failure(.keyNotFound))
        XCTAssertEqual(reopened.editorState, .error(.keyNotFound))

        // Cancelling Touch ID on reset must NOT delete the vault.
        await keyStore.setNextError(.authenticationCancelled)
        let cancelledReset = await reopened.resetUnreadableVault()
        assertFailure(cancelledReset, equals: .authenticationCancelled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultURL.path))

        // Approving Touch ID on reset removes unreadable vault cleanly.
        let resetResult = await reopened.resetUnreadableVault()
        assertSuccess(resetResult)
        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultURL.path))
        XCTAssertEqual(reopened.runtimeState, .empty)
        XCTAssertEqual(reopened.editorState, .empty)
    }

    func testFirstSaveFailureRollsBackNewlyCreatedKeychainKey() async throws {
        let keyStore = InMemoryRedactionKeyStore()
        // Point vaultFileURL to an impossible path (existing regular file used as parent directory).
        let blockingFile = tempDir.appendingPathComponent("not-a-dir")
        try Data("block".utf8).write(to: blockingFile)
        let unwritableVaultURL = blockingFile.appendingPathComponent("redaction-rules.vault")

        let vault = RedactionRulesVault(vaultFileURL: unwritableVaultURL, keyStore: keyStore)
        let result = await vault.saveEditedPayload(RedactionRulesPayload(customSensitiveKeywords: ["RollbackMe"]))
        if case .success = result {
            XCTFail("Expected persistence failure for unwritable vault path")
        }
        let storedCount = await keyStore.storedKeyCount()
        let deleted = await keyStore.deletedKeyIDs
        XCTAssertEqual(storedCount, 0, "Orphaned Keychain key must be rolled back when disk write fails")
        XCTAssertEqual(deleted.count, 1)
    }
}
