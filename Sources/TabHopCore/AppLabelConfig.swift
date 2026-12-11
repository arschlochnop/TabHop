import Foundation

/// Curated macOS Finder-style tag colors for distinguishing apps (e.g. multi-instance WeChat).
public enum AppLabelColor: String, Codable, CaseIterable, Hashable, Sendable {
    case none
    case blue
    case green
    case orange
    case red
    case purple
    case pink
    case yellow
    case gray

    public var displayName: String {
        switch self {
        case .none: return "无"
        case .blue: return "蓝色"
        case .green: return "绿色"
        case .orange: return "橙色"
        case .red: return "红色"
        case .purple: return "紫色"
        case .pink: return "粉色"
        case .yellow: return "黄色"
        case .gray: return "灰色"
        }
    }
}

/// User-configured custom display alias and optional color tag bound to an app's Bundle ID.
public struct AppCustomLabel: Codable, Equatable, Hashable, Sendable {
    public var alias: String
    public var color: AppLabelColor

    public init(alias: String = "", color: AppLabelColor = .none) {
        self.alias = alias
        self.color = color
    }

    public var trimmedAlias: String {
        alias.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isEmpty: Bool {
        trimmedAlias.isEmpty && color == .none
    }

    private enum CodingKeys: String, CodingKey {
        case alias
        case color
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.alias = try container.decodeIfPresent(String.self, forKey: .alias) ?? ""
        self.color = try container.decodeIfPresent(AppLabelColor.self, forKey: .color) ?? .none
    }
}

/// Pure presentation output for a switcher tile after applying any custom app label.
public struct ResolvedTilePresentation: Equatable, Sendable {
    public let primaryTitle: String
    public let secondarySubtitle: String?
    public let effectiveAppName: String
    public let colorTag: AppLabelColor

    public init(
        primaryTitle: String,
        secondarySubtitle: String?,
        effectiveAppName: String,
        colorTag: AppLabelColor
    ) {
        self.primaryTitle = primaryTitle
        self.secondarySubtitle = secondarySubtitle
        self.effectiveAppName = effectiveAppName
        self.colorTag = colorTag
    }
}

/// Resolves tile text and color tag from a `WindowItem` and user-configured `AppCustomLabel` map.
public enum AppLabelResolver {
    public static func resolve(
        item: WindowItem,
        labels: [String: AppCustomLabel]
    ) -> ResolvedTilePresentation {
        let label = item.bundleIdentifier.flatMap { labels[$0] }
        let alias = label?.trimmedAlias ?? ""
        let color = label?.color ?? .none

        let effectiveAppName = alias.isEmpty ? item.appName : alias
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)

        // When a window has no distinct title (empty, app entry, or identical to the default app name
        // such as WeChat's main window titled "微信"), promote the custom alias directly to the primary line.
        let primaryTitle: String
        if trimmedTitle.isEmpty || (!alias.isEmpty && trimmedTitle == item.appName) {
            primaryTitle = effectiveAppName
        } else {
            primaryTitle = trimmedTitle
        }

        let secondarySubtitle: String? = (primaryTitle != effectiveAppName) ? effectiveAppName : nil

        return ResolvedTilePresentation(
            primaryTitle: primaryTitle,
            secondarySubtitle: secondarySubtitle,
            effectiveAppName: effectiveAppName,
            colorTag: color
        )
    }

    /// Removes empty label entries and normalizes whitespace in aliases before persistence.
    public static func sanitized(_ labels: [String: AppCustomLabel]) -> [String: AppCustomLabel] {
        var result: [String: AppCustomLabel] = [:]
        for (rawKey, rawLabel) in labels {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            let normalized = AppCustomLabel(alias: rawLabel.trimmedAlias, color: rawLabel.color)
            guard !normalized.isEmpty else { continue }
            result[key] = normalized
        }
        return result
    }
}
