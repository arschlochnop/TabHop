import Foundation

public struct ShortcutModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let option = ShortcutModifiers(rawValue: 1 << 0)
    public static let command = ShortcutModifiers(rawValue: 1 << 1)
    public static let control = ShortcutModifiers(rawValue: 1 << 2)
    public static let shift = ShortcutModifiers(rawValue: 1 << 3)
}

public struct ShortcutSpec: Codable, Hashable, Sendable {
    public static let tabKeyCode: UInt32 = 48

    public var keyCode: UInt32
    public var modifiers: ShortcutModifiers

    public init(keyCode: UInt32, modifiers: ShortcutModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public static let defaultShortcut = ShortcutSpec(
        keyCode: tabKeyCode,
        modifiers: [.option]
    )

    public static let commandTabShortcut = ShortcutSpec(
        keyCode: tabKeyCode,
        modifiers: [.command]
    )

    public var isValidForSwitcher: Bool {
        // Must have at least one non-Shift modifier (so holding it can hold the switcher open).
        let primaryModifiers = modifiers.subtracting(.shift)
        return !primaryModifiers.isEmpty
    }

    /// True when the shortcut collides with macOS Dock's reserved `⌘Tab` / `⌘⇧Tab` switcher
    /// and therefore must be intercepted via `CGEventTap` instead of Carbon `RegisterEventHotKey`.
    public var requiresEventTap: Bool {
        keyCode == Self.tabKeyCode && modifiers.subtracting(.shift) == [.command]
    }
}

public struct AppPreferences: Codable, Equatable, Sendable {
    public var shortcut: ShortcutSpec
    public var includeMinimized: Bool
    public var includeWindowlessApps: Bool
    public var excludedBundleIDs: [String]
    public var appLabels: [String: AppCustomLabel]
    public var launchAtLogin: Bool

    public init(
        shortcut: ShortcutSpec = .defaultShortcut,
        includeMinimized: Bool = true,
        includeWindowlessApps: Bool = true,
        excludedBundleIDs: [String] = [],
        appLabels: [String: AppCustomLabel] = [:],
        launchAtLogin: Bool = false
    ) {
        self.shortcut = shortcut
        self.includeMinimized = includeMinimized
        self.includeWindowlessApps = includeWindowlessApps
        self.excludedBundleIDs = excludedBundleIDs
        self.appLabels = appLabels
        self.launchAtLogin = launchAtLogin
    }

    private enum CodingKeys: String, CodingKey {
        case shortcut
        case includeMinimized
        case includeWindowlessApps
        case excludedBundleIDs
        case appLabels
        case launchAtLogin
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.shortcut = try container.decodeIfPresent(ShortcutSpec.self, forKey: .shortcut) ?? .defaultShortcut
        self.includeMinimized = try container.decodeIfPresent(Bool.self, forKey: .includeMinimized) ?? true
        self.includeWindowlessApps = try container.decodeIfPresent(Bool.self, forKey: .includeWindowlessApps) ?? true
        self.excludedBundleIDs = try container.decodeIfPresent([String].self, forKey: .excludedBundleIDs) ?? []
        self.appLabels = try container.decodeIfPresent([String: AppCustomLabel].self, forKey: .appLabels) ?? [:]
        self.launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
    }
}
