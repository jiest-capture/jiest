import Foundation

/// JSON backup of preferences with secrets stripped.
/// Keychain items and encrypted custom redaction rules/keywords (`RedactionRulesVault`) are never written.
enum PreferencesPortability {
    struct Document: Codable, Equatable {
        var formatVersion: Int
        var exportedAt: Date
        var preferences: AppPreferences
    }

    static func exportData(from preferences: AppPreferences) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let document = Document(
            formatVersion: 1,
            exportedAt: Date(),
            preferences: strippingSecrets(preferences)
        )
        return try encoder.encode(document)
    }

    static func importPreferences(from data: Data, mergingInto current: AppPreferences) throws -> AppPreferences {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(Document.self, from: data)
        return mergingSecrets(from: current, into: document.preferences)
    }

    static func strippingSecrets(_ preferences: AppPreferences) -> AppPreferences {
        var copy = preferences
        copy.s3UploadConfig.accessKeyID = ""
        copy.cloudUploadConfig.s3Config.accessKeyID = ""
        copy.cloudUploadConfig.webhookConfig.authorizationHeader = ""
        return copy
    }

    static func mergingSecrets(from current: AppPreferences, into imported: AppPreferences) -> AppPreferences {
        var merged = imported
        if merged.s3UploadConfig.accessKeyID.isEmpty {
            merged.s3UploadConfig.accessKeyID = current.s3UploadConfig.accessKeyID
        }
        if merged.cloudUploadConfig.s3Config.accessKeyID.isEmpty {
            merged.cloudUploadConfig.s3Config.accessKeyID = current.cloudUploadConfig.s3Config.accessKeyID
        }
        if merged.cloudUploadConfig.webhookConfig.authorizationHeader.isEmpty {
            merged.cloudUploadConfig.webhookConfig.authorizationHeader = current.cloudUploadConfig.webhookConfig.authorizationHeader
        }
        return merged
    }
}
