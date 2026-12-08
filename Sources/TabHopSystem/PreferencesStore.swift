import Foundation
import TabHopCore

/// Persists `AppPreferences` as a human-readable JSON file inside Application Support
/// (`~/Library/Application Support/TabHop/preferences.json`) so backups/imports work cleanly,
/// while transparently migrating any legacy `UserDefaults` settings on first load.
@MainActor
public final class PreferencesStore {
    public static let fileName = "preferences.json"
    private static let legacyDefaultsKey = "TabHop.AppPreferences.v1"

    public let dataDirectoryURL: URL
    public let fileURL: URL
    private let defaults: UserDefaults

    public init(
        dataDirectoryURL: URL? = nil,
        defaults: UserDefaults = .standard
    ) {
        let baseDir = dataDirectoryURL ?? Self.defaultDataDirectoryURL()
        self.dataDirectoryURL = baseDir
        self.fileURL = baseDir.appendingPathComponent(Self.fileName, isDirectory: false)
        self.defaults = defaults
    }

    public static func defaultDataDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("TabHop", isDirectory: true)
    }

    public func load() -> AppPreferences {
        if let fileData = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(AppPreferences.self, from: fileData)
        {
            return sanitize(decoded)
        }

        // Transparent one-time migration from legacy UserDefaults storage.
        if let legacyData = defaults.data(forKey: Self.legacyDefaultsKey),
           let decoded = try? JSONDecoder().decode(AppPreferences.self, from: legacyData)
        {
            let migrated = sanitize(decoded)
            save(migrated)
            return migrated
        }

        let initial = AppPreferences()
        save(initial)
        return initial
    }

    public func save(_ preferences: AppPreferences) {
        let sanitized = sanitize(preferences)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(sanitized) else { return }

        do {
            try FileManager.default.createDirectory(at: dataDirectoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Keep UserDefaults fallback even if disk write fails in restricted environments.
        }
        defaults.set(data, forKey: Self.legacyDefaultsKey)
    }

    private func sanitize(_ preferences: AppPreferences) -> AppPreferences {
        var copy = preferences
        if !copy.shortcut.isValidForSwitcher {
            copy.shortcut = .defaultShortcut
        }
        return copy
    }
}
