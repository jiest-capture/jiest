import Foundation

/// User-selectable application display language persisted in `AppPreferences`.
///
/// Defaults to `.system`, which automatically matches the macOS preferred languages list
/// (`zh-Hans`, `zh-Hant`, `en`) and falls back to English when no supported language matches.
public enum AppLanguage: String, Sendable, Codable, CaseIterable, Hashable, Identifiable {
    case system = "system"
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"

    public var id: String { rawValue }

    /// Concise human-readable label for Preferences language pickers.
    /// Explicit languages keep their native endonyms so users can always recognize their own language.
    public var displayName: String {
        switch self {
        case .system:
            return L10n.tr("language.system")
        case .english:
            return ResolvedAppLanguage.english.nativeName
        case .simplifiedChinese:
            return ResolvedAppLanguage.simplifiedChinese.nativeName
        case .traditionalChinese:
            return ResolvedAppLanguage.traditionalChinese.nativeName
        }
    }

    /// Label for Preferences pickers that appends the resolved system language for `.system`
    /// (for example: `"Follow System (English)"` / `"跟随系统（简体中文）"`).
    public func pickerDisplayName(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        switch self {
        case .system:
            let resolved = Self.resolve(preference: .system, preferredLanguages: preferredLanguages)
            return L10n.tr("language.system_with_match", resolved.nativeName)
        case .english, .simplifiedChinese, .traditionalChinese:
            return displayName
        }
    }

    /// Resolves a user preference (`AppLanguage`) against an ordered list of BCP-47 OS preferred
    /// language identifiers (`Locale.preferredLanguages` by default).
    ///
    /// Matching rules when `preference == .system`:
    /// - Scans `preferredLanguages` in priority order.
    /// - Traditional Chinese (`zh-Hant`, `zh-TW`, `zh-HK`, `zh-MO`, or `zh` with `Hant` script) -> `.traditionalChinese`.
    /// - Simplified Chinese (`zh-Hans`, `zh-CN`, `zh-SG`, or bare `zh`) -> `.simplifiedChinese`.
    /// - English (`en`, `en-*`) -> `.english`.
    /// - If no supported language matches (e.g. `ja-JP`, `fr-FR`, empty list), defaults to `.english`.
    public static func resolve(
        preference: AppLanguage,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> ResolvedAppLanguage {
        switch preference {
        case .english:
            return .english
        case .simplifiedChinese:
            return .simplifiedChinese
        case .traditionalChinese:
            return .traditionalChinese
        case .system:
            return resolveSystemLanguage(from: preferredLanguages)
        }
    }

    private static func resolveSystemLanguage(from preferredLanguages: [String]) -> ResolvedAppLanguage {
        for rawTag in preferredLanguages {
            let normalized = rawTag
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
                .lowercased()
            guard !normalized.isEmpty else { continue }

            let subtags = normalized.split(separator: "-").map(String.init)
            guard let primary = subtags.first else { continue }

            if primary == "en" {
                return .english
            }

            if primary == "zh" {
                let qualifiers = subtags.dropFirst()
                // Explicit BCP-47 script tag takes precedence over region subtags.
                if qualifiers.contains("hant") {
                    return .traditionalChinese
                }
                if qualifiers.contains("hans") {
                    return .simplifiedChinese
                }
                if qualifiers.contains("tw") || qualifiers.contains("hk") || qualifiers.contains("mo") {
                    return .traditionalChinese
                }
                // Covers zh-CN, zh-SG, and bare "zh".
                return .simplifiedChinese
            }
        }

        // Default fallback when the OS uses an unsupported language or preferredLanguages is empty.
        return .english
    }
}

/// Concrete resolved localization bundled in `Resources/<lprojCode>.lproj`.
public enum ResolvedAppLanguage: String, Sendable, CaseIterable, Hashable, Identifiable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"

    public var id: String { rawValue }

    /// Directory name prefix of the `.lproj` bundle (`"en"`, `"zh-Hans"`, `"zh-Hant"`).
    public var lprojCode: String { rawValue }

    /// `Locale` corresponding to this resolved language for date/number/string formatting.
    public var locale: Locale {
        Locale(identifier: rawValue)
    }

    /// Native endonym displayed across language selection UI.
    public var nativeName: String {
        switch self {
        case .english:
            return "English"
        case .simplifiedChinese:
            return "简体中文"
        case .traditionalChinese:
            return "繁體中文"
        }
    }
}
