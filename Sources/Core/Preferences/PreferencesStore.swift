import Combine
import Foundation

/// Observable, UserDefaults-backed persistence store for `AppPreferences`.
/// Preserves legacy plaintext redaction rules across preference updates until `RedactionRulesVault`
/// confirms encrypted migration and explicitly calls `clearLegacyPlaintextRedactionPayload()`.
@MainActor
public final class PreferencesStore: ObservableObject {
    public static let defaultStorageKey = "com.jiest.preferences.v1"

    private struct LegacyRedactionPayloadEnvelope: Codable {
        var customRedactionRules: [CustomRedactionRule]?
        var customSensitiveKeywords: [String]?
    }

    @Published public var preferences: AppPreferences {
        didSet {
            guard preferences != oldValue else { return }
            persist(preferences)
        }
    }

    /// Non-empty legacy plaintext custom rules/keywords found in `UserDefaults` from older builds,
    /// awaiting encrypted migration into `RedactionRulesVault`.
    public private(set) var pendingLegacyRedactionPayload: RedactionRulesPayload?

    public var backingUserDefaults: UserDefaults { userDefaults }
    private let userDefaults: UserDefaults
    private let storageKey: String
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = PreferencesStore.defaultStorageKey
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()

        if let data = userDefaults.data(forKey: storageKey),
           let decoded = try? decoder.decode(AppPreferences.self, from: data) {
            self.preferences = decoded
            if let legacy = try? decoder.decode(LegacyRedactionPayloadEnvelope.self, from: data) {
                let payload = RedactionRulesPayload(
                    customRedactionRules: legacy.customRedactionRules ?? [],
                    customSensitiveKeywords: legacy.customSensitiveKeywords ?? []
                )
                self.pendingLegacyRedactionPayload = payload.isEmpty ? nil : payload
            } else {
                self.pendingLegacyRedactionPayload = nil
            }
        } else {
            self.preferences = AppPreferences()
            self.pendingLegacyRedactionPayload = nil
        }
    }

    public func update(_ mutate: (inout AppPreferences) -> Void) {
        var copy = preferences
        mutate(&copy)
        preferences = copy
    }

    public func resetToDefaults() {
        preferences = AppPreferences()
    }

    /// Permanently scrubs legacy plaintext custom rules and sensitive keywords from `UserDefaults`
    /// once encrypted vault migration has committed to disk and Keychain.
    public func clearLegacyPlaintextRedactionPayload() {
        guard pendingLegacyRedactionPayload != nil else { return }
        pendingLegacyRedactionPayload = nil
        persist(preferences)
    }

    private func persist(_ value: AppPreferences) {
        do {
            var data = try encoder.encode(value)
            if let legacy = pendingLegacyRedactionPayload, !legacy.isEmpty {
                data = try mergingLegacyRedactionPayload(legacy, into: data)
            }
            userDefaults.set(data, forKey: storageKey)
        } catch {
            BSLog.app.error("Failed to persist preferences: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func mergingLegacyRedactionPayload(_ legacy: RedactionRulesPayload, into encodedPreferences: Data) throws -> Data {
        guard var prefsObject = try JSONSerialization.jsonObject(with: encodedPreferences) as? [String: Any] else {
            return encodedPreferences
        }
        let legacyData = try encoder.encode(legacy)
        if let legacyObject = try JSONSerialization.jsonObject(with: legacyData) as? [String: Any] {
            if !legacy.customRedactionRules.isEmpty, let rawRules = legacyObject["customRedactionRules"] {
                prefsObject["customRedactionRules"] = rawRules
            }
            if !legacy.customSensitiveKeywords.isEmpty, let rawKeywords = legacyObject["customSensitiveKeywords"] {
                prefsObject["customSensitiveKeywords"] = rawKeywords
            }
        }
        return try JSONSerialization.data(withJSONObject: prefsObject)
    }
}
