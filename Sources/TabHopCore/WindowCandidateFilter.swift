import Foundation

/// Value-type representation of a WindowServer window row used by candidate pre-filtering.
public struct WindowCandidateInput: Equatable, Sendable {
    public let windowID: UInt32
    public let pid: Int32
    public let level: Int32
    public let parentWindowID: UInt32
    public let isDocumentSurface: Bool
    public let isOrderedIn: Bool
    public let isMinimizedTag: Bool
    public let isHiddenAppTag: Bool
    public let hasManagedDocumentTag: Bool
    public let appIsHidden: Bool
    public let bounds: WindowRect?

    public init(
        windowID: UInt32,
        pid: Int32,
        level: Int32,
        parentWindowID: UInt32,
        isDocumentSurface: Bool,
        isOrderedIn: Bool,
        isMinimizedTag: Bool,
        isHiddenAppTag: Bool,
        hasManagedDocumentTag: Bool,
        appIsHidden: Bool,
        bounds: WindowRect?
    ) {
        self.windowID = windowID
        self.pid = pid
        self.level = level
        self.parentWindowID = parentWindowID
        self.isDocumentSurface = isDocumentSurface
        self.isOrderedIn = isOrderedIn
        self.isMinimizedTag = isMinimizedTag
        self.isHiddenAppTag = isHiddenAppTag
        self.hasManagedDocumentTag = hasManagedDocumentTag
        self.appIsHidden = appIsHidden
        self.bounds = bounds
    }
}

/// Single source of truth for filtering raw WindowServer window rows into candidate app windows.
/// Used uniformly across full-mode reconciliation, single-app refreshes, background probing, and AX events.
///
/// Verified live on macOS 26.7.1 (Build 25G241):
/// - All visible windows (current desktop, other desktops, and native fullscreen spaces) carry
///   `isDocumentSurface == true` (tags bit 0) and `isOrderedIn == true` (attributes bit 1 = 0x2).
/// - Minimized windows (current & other desktops) carry `isMinimizedTag == true` (tags bit 60).
/// - Cmd+H hidden-app windows carry `isHiddenAppTag == true` (tags bit 39) and `appIsHidden == true`.
/// - Closed/ordered-out background surfaces (e.g. Music after Cmd+W: `tags=0x0300000100480001`,
///   `attr=0x1`) still have `hasManagedDocumentTag` (bits 56-57) set, so we intentionally do NOT
///   accept windows solely because of `hasManagedDocumentTag` — rejecting ghost surfaces upfront.
/// - Native macOS tabs (Finder / Terminal): only the active tab window has `isOrderedIn == true`.
public enum WindowCandidateFilter {
    public static func shouldInclude(
        _ candidate: WindowCandidateInput,
        minimumWindowSize: Double
    ) -> Bool {
        guard candidate.level == 0,
              candidate.parentWindowID == 0,
              candidate.isDocumentSurface
        else {
            return false
        }

        let isLiveOrMinimizedOrHidden =
            candidate.isOrderedIn
            || candidate.isMinimizedTag
            || candidate.isHiddenAppTag
            || candidate.appIsHidden
        guard isLiveOrMinimizedOrHidden else {
            return false
        }

        // Reject tiny surfaces when the window is neither minimized nor belonging to a hidden app.
        if !candidate.isMinimizedTag && !candidate.appIsHidden && !candidate.isHiddenAppTag,
           let rect = candidate.bounds,
           (rect.width < minimumWindowSize || rect.height < minimumWindowSize)
        {
            return false
        }

        return true
    }
}
