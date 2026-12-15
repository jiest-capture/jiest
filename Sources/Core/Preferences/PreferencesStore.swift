import Combine
import Foundation

/// Observable, UserDefaults-backed persistence store for `AppPreferences`.
@MainActor
public final class PreferencesStore: ObservableObject {
    public static let defaultStorageKey = "com.jiest.preferences.v1"

    @Published public var preferences: AppPreferences {
        didSet {
            guard preferences != oldValue else { return }
            persist(preferences)
        }
    }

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
        } else {
            self.preferences = AppPreferences()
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

    private func persist(_ value: AppPreferences) {
        do {
            let data = try encoder.encode(value)
            userDefaults.set(data, forKey: storageKey)
        } catch {
            BSLog.app.error("Failed to persist preferences: \(error.localizedDescription, privacy: .public)")
        }
    }
}
