import Combine
import Foundation

public extension Notification.Name {
    /// Posted on the main actor whenever the active application language changes.
    /// AppKit menus/windows and SwiftUI views observe this to update live without restarting.
    static let jiestLanguageDidChange = Notification.Name("com.jiest.languageDidChange")
}

/// Thread-safe localization controller managing live language switching and `.lproj` bundle lookup.
///
/// Internal mutable state (`preferredLanguage`, `resolvedLanguage`, `revision`, and `.lproj` bundle cache)
/// is guarded by an `NSLock`, making reads safe from any thread/actor while UI updates happen on `@MainActor`.
public final class LocalizationManager: ObservableObject, @unchecked Sendable {
    public static let shared = LocalizationManager()

    private static let missingTranslationSentinel = "__JIEST_MISSING_LOCALIZATION_KEY__"

    private let lock = NSLock()
    private let rootBundle: Bundle
    private var _preferredLanguage: AppLanguage
    private var _resolvedLanguage: ResolvedAppLanguage
    private var _revision: UInt64 = 0
    private var bundleCache: [ResolvedAppLanguage: Bundle] = [:]

    public init(
        bundle: Bundle = .main,
        initialLanguage: AppLanguage = .system,
        preferredLanguages: [String]? = nil
    ) {
        self.rootBundle = bundle
        self._preferredLanguage = initialLanguage
        self._resolvedLanguage = AppLanguage.resolve(
            preference: initialLanguage,
            preferredLanguages: preferredLanguages ?? Locale.preferredLanguages
        )
    }

    /// Current user language preference (`.system`, `.english`, `.simplifiedChinese`, `.traditionalChinese`).
    public var preferredLanguage: AppLanguage {
        lock.withLock { _preferredLanguage }
    }

    /// Concrete active localization bundle currently used for `L10n.tr(...)` lookups.
    public var resolvedLanguage: ResolvedAppLanguage {
        lock.withLock { _resolvedLanguage }
    }

    /// Active `Locale` matching `resolvedLanguage`.
    public var locale: Locale {
        resolvedLanguage.locale
    }

    /// Monotonically increasing counter incremented on each live language change.
    public var revision: UInt64 {
        lock.withLock { _revision }
    }

    /// Applies a new `AppLanguage` live without restarting the app.
    ///
    /// Updates cached state, notifies SwiftUI `ObservableObject` subscribers via `objectWillChange`,
    /// and posts `Notification.Name.jiestLanguageDidChange`.
    @MainActor
    public func apply(
        language: AppLanguage,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) {
        let nextResolved = AppLanguage.resolve(
            preference: language,
            preferredLanguages: preferredLanguages
        )
        let didChange: Bool = lock.withLock {
            let changed = (_preferredLanguage != language) || (_resolvedLanguage != nextResolved)
            if changed {
                _preferredLanguage = language
                _resolvedLanguage = nextResolved
                _revision &+= 1
            }
            return changed
        }

        guard didChange else { return }

        objectWillChange.send()
        NotificationCenter.default.post(
            name: .jiestLanguageDidChange,
            object: self,
            userInfo: [
                "language": language.rawValue,
                "resolvedLanguage": nextResolved.rawValue
            ]
        )
    }

    /// Re-evaluates `.system` language resolution (for example if the OS preferred language changes).
    @MainActor
    public func refreshSystemLanguage(preferredLanguages: [String] = Locale.preferredLanguages) {
        let currentPref = preferredLanguage
        guard currentPref == .system else { return }
        apply(language: .system, preferredLanguages: preferredLanguages)
    }

    /// Returns the loaded `.lproj` `Bundle` for `language`, falling back to `en.lproj` and then `rootBundle`.
    public func bundle(for language: ResolvedAppLanguage) -> Bundle {
        lock.withLock {
            bundleLocked(for: language)
        }
    }

    /// Returns the exact `.lproj` `Bundle` for `language` without fallback, or `nil` if absent from `rootBundle`.
    public func exactBundle(for language: ResolvedAppLanguage) -> Bundle? {
        guard let path = rootBundle.path(forResource: language.lprojCode, ofType: "lproj") else {
            return nil
        }
        return Bundle(path: path)
    }

    /// Looks up a localized string for `key` in the currently active language.
    public func localizedString(forKey key: String) -> String {
        let active = resolvedLanguage
        return localizedString(forKey: key, language: active)
    }

    /// Looks up a localized string for `key` in a specific `ResolvedAppLanguage`.
    public func localizedString(forKey key: String, language: ResolvedAppLanguage) -> String {
        let primaryBundle = bundle(for: language)
        let value = primaryBundle.localizedString(
            forKey: key,
            value: Self.missingTranslationSentinel,
            table: nil
        )
        if value != Self.missingTranslationSentinel {
            return value
        }

        if language != .english {
            let fallbackBundle = bundle(for: .english)
            let fallbackValue = fallbackBundle.localizedString(
                forKey: key,
                value: Self.missingTranslationSentinel,
                table: nil
            )
            if fallbackValue != Self.missingTranslationSentinel {
                return fallbackValue
            }
        }

        return key
    }

    /// Looks up a localized format template for `key` in the active language and formats it with `arguments`.
    public func localizedString(forKey key: String, arguments: [CVarArg]) -> String {
        let active = resolvedLanguage
        return localizedString(forKey: key, language: active, arguments: arguments)
    }

    /// Looks up a localized format template for `key` in a specific `ResolvedAppLanguage` and formats it.
    public func localizedString(
        forKey key: String,
        language: ResolvedAppLanguage,
        arguments: [CVarArg]
    ) -> String {
        let template = localizedString(forKey: key, language: language)
        guard !arguments.isEmpty else { return template }
        return String(format: template, locale: language.locale, arguments: arguments)
    }

    private func bundleLocked(for language: ResolvedAppLanguage) -> Bundle {
        if let cached = bundleCache[language] {
            return cached
        }
        if let path = rootBundle.path(forResource: language.lprojCode, ofType: "lproj"),
           let langBundle = Bundle(path: path) {
            bundleCache[language] = langBundle
            return langBundle
        }
        if language != .english,
           let enPath = rootBundle.path(forResource: ResolvedAppLanguage.english.lprojCode, ofType: "lproj"),
           let enBundle = Bundle(path: enPath) {
            bundleCache[language] = enBundle
            return enBundle
        }
        bundleCache[language] = rootBundle
        return rootBundle
    }
}

/// Concise global localization lookup API shared across Core, UI, Capture, Canvas, System, and Tools.
public enum L10n {
    /// Looks up a plain localized string in the currently active language.
    public static func tr(_ key: String) -> String {
        LocalizationManager.shared.localizedString(forKey: key)
    }

    /// Looks up a localized format string in the currently active language and applies `CVarArg` formatting.
    public static func tr(_ key: String, _ args: CVarArg...) -> String {
        LocalizationManager.shared.localizedString(forKey: key, arguments: args)
    }

    /// Looks up a plain localized string in a specific `ResolvedAppLanguage` (useful for deterministic testing).
    public static func tr(_ key: String, language: ResolvedAppLanguage) -> String {
        LocalizationManager.shared.localizedString(forKey: key, language: language)
    }

    /// Looks up a localized format string in a specific `ResolvedAppLanguage` and applies `CVarArg` formatting.
    public static func tr(_ key: String, language: ResolvedAppLanguage, _ args: CVarArg...) -> String {
        LocalizationManager.shared.localizedString(forKey: key, language: language, arguments: args)
    }
}
