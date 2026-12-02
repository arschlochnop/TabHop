import Foundation

/// Value-type snapshot of a candidate window whose AXUIElement handle was not yet resolved.
public struct UnresolvedWindowCandidate: Equatable, Sendable {
    public let windowID: WindowID
    public let windowNumber: UInt32
    public let spaceLocation: WindowSpaceLocation
    public let isFullscreen: Bool
    public let isMinimized: Bool
    public let isAppHidden: Bool
    public let frame: WindowRect?
    public let hasWSRow: Bool

    public init(
        windowID: WindowID,
        windowNumber: UInt32,
        spaceLocation: WindowSpaceLocation,
        isFullscreen: Bool,
        isMinimized: Bool,
        isAppHidden: Bool,
        frame: WindowRect?,
        hasWSRow: Bool
    ) {
        self.windowID = windowID
        self.windowNumber = windowNumber
        self.spaceLocation = spaceLocation
        self.isFullscreen = isFullscreen
        self.isMinimized = isMinimized
        self.isAppHidden = isAppHidden
        self.frame = frame
        self.hasWSRow = hasWSRow
    }
}

/// Value-type input to `AppResultMerger.merge`.
public struct AppResultMergeInput: Equatable, Sendable {
    public let pid: Int32
    public let bundleIdentifier: String?
    public let appName: String
    public let appIsHidden: Bool
    public let isAppExcluded: Bool
    public let resolvedWindows: [WindowMetadata]
    public let unresolvedCandidates: [UnresolvedWindowCandidate]
    public let priorRecords: [WindowID: WindowMetadata]
    public let now: TimeInterval

    public init(
        pid: Int32,
        bundleIdentifier: String?,
        appName: String,
        appIsHidden: Bool,
        isAppExcluded: Bool = false,
        resolvedWindows: [WindowMetadata],
        unresolvedCandidates: [UnresolvedWindowCandidate],
        priorRecords: [WindowID: WindowMetadata],
        now: TimeInterval
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.appIsHidden = appIsHidden
        self.isAppExcluded = isAppExcluded
        self.resolvedWindows = resolvedWindows
        self.unresolvedCandidates = unresolvedCandidates
        self.priorRecords = priorRecords
        self.now = now
    }
}

/// Value-type output produced by `AppResultMerger.merge`.
public struct AppResultMergeOutput: Equatable, Sendable {
    public let finalWindows: [WindowMetadata]
    public let probeWindowIDs: Set<WindowID>

    public init(finalWindows: [WindowMetadata], probeWindowIDs: Set<WindowID>) {
        self.finalWindows = finalWindows
        self.probeWindowIDs = probeWindowIDs
    }
}

/// Pure decision function that merges an app's AX-resolved windows and unresolved WindowServer
/// candidates against prior store records and `ProbeCoverageTracker`.
public enum AppResultMerger {
    public static func merge(
        _ input: AppResultMergeInput,
        tracker: inout ProbeCoverageTracker
    ) -> AppResultMergeOutput {
        var finalWindows = input.resolvedWindows
        var probeWindowIDs = Set<WindowID>()

        for meta in input.resolvedWindows {
            tracker.markResolved(meta.id)
        }

        // Item 6: Excluded apps are never probed and never emit provisional entries.
        if input.isAppExcluded {
            return AppResultMergeOutput(finalWindows: finalWindows, probeWindowIDs: [])
        }

        for candidate in input.unresolvedCandidates {
            let existing = input.priorRecords[candidate.windowID]
            let hasConfirmedPrior = (existing != nil && existing?.isProvisional == false)
            let decision = tracker.decideDisplayForUnresolved(
                windowID: candidate.windowID,
                hasConfirmedPriorRecord: hasConfirmedPrior,
                isMinimized: candidate.isMinimized,
                now: input.now
            )

            switch decision {
            case .retainConfirmedRecord:
                if var kept = existing {
                    kept.spaceLocation = candidate.spaceLocation
                    kept.isOnCurrentSpace = candidate.spaceLocation.isOnCurrentSpace
                    kept.isFullScreen = candidate.isFullscreen
                    kept.isAppHidden = input.appIsHidden || candidate.isAppHidden
                    if let cgRect = candidate.frame {
                        kept.frame = cgRect
                    }
                    if candidate.hasWSRow {
                        kept.isMinimized = candidate.isMinimized
                    }
                    finalWindows.append(kept)
                    probeWindowIDs.insert(candidate.windowID)
                }

            case .emitProvisionalAndContinueProbe:
                if candidate.hasWSRow {
                    let provisional = WindowMetadata(
                        id: candidate.windowID,
                        windowNumber: candidate.windowNumber,
                        pid: input.pid,
                        bundleIdentifier: input.bundleIdentifier,
                        appName: input.appName,
                        title: "",
                        role: "AXWindow",
                        subrole: "AXStandardWindow",
                        isMinimized: candidate.isMinimized,
                        isFullScreen: candidate.isFullscreen,
                        frame: candidate.frame ?? .zero,
                        isOnCurrentSpace: candidate.spaceLocation.isOnCurrentSpace,
                        isAppHidden: input.appIsHidden || candidate.isAppHidden,
                        spaceLocation: candidate.spaceLocation,
                        isProvisional: true
                    )
                    finalWindows.append(provisional)
                    probeWindowIDs.insert(candidate.windowID)
                }

            case .suppressDisplayAndContinueProbe:
                if candidate.hasWSRow {
                    probeWindowIDs.insert(candidate.windowID)
                }

            case .dropAsUnresolvable:
                break
            }
        }

        return AppResultMergeOutput(
            finalWindows: finalWindows,
            probeWindowIDs: probeWindowIDs
        )
    }
}
