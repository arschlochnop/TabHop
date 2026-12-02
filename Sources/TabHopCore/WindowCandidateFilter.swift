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
/// Used uniformly across full-mode reconciliation, single-app refreshes, and background probing.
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
            || candidate.hasManagedDocumentTag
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
