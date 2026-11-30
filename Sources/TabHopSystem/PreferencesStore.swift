import Foundation
import TabHopCore

@MainActor
public final class PreferencesStore {
    private static let key = "TabHop.AppPreferences.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> AppPreferences {
        guard let data = defaults.data(forKey: Self.key),
              let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data)
        else {
            return AppPreferences()
        }
        var prefs = decoded
        if !prefs.shortcut.isValidForSwitcher {
            prefs.shortcut = .defaultShortcut
        }
        return prefs
    }

    public func save(_ preferences: AppPreferences) {
        if let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
