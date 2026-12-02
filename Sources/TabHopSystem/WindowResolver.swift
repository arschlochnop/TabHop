import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import TabHopCore
import TabHopPrivateAPI

/// Lightweight value snapshot of a regular running application captured on MainActor.
struct AppSnapshot: Sendable {
    let pid: pid_t
    let bundleIdentifier: String?
    let localizedName: String
    let isHidden: Bool
    let isActive: Bool
}

/// Unified per-app resolution payload emitted by both `WindowResolver` (fast pass, no probing)
/// and `ProbeScheduler` (background remote-token probing).
struct AppResolutionResult: @unchecked Sendable {
    let pid: pid_t
    let resolvedWindows: [WindowMetadata]
    let resolvedElements: [(WindowID, AXUIElement)]
    let unresolvedCandidates: [UnresolvedWindowCandidate]
    let observedWSWindowIDs: Set<WindowID>
    let focusedID: WindowID?
    let apiDisabled: Bool
    let appUnresponsive: Bool
    /// Populated for background probe passes emitted by `ProbeScheduler`.
    let probeOutcome: ProbeStopOutcome?
    let probeNextCursor: UInt64?
    /// When `true`, only `probedWindowIDs` were evaluated by `ProbeScheduler`; already-resolved
    /// windows of the same PID that were not probed are preserved during merge.
    let isIncrementalProbe: Bool
    let probedWindowIDs: Set<WindowID>
}

/// Resolves an application's AX windows (reading published AX attributes and reusing cached
/// handles) WITHOUT performing remote-token probing. Probing is owned by `ProbeScheduler`.
final class WindowResolver: Sendable {
    let bridge: any WindowServerBridge
    let registry: AXElementRegistry

    init(bridge: any WindowServerBridge, registry: AXElementRegistry) {
        self.bridge = bridge
        self.registry = registry
    }

    /// Filters WindowServer rows for a given app using the single shared `WindowCandidateFilter`.
    static func filterCandidateRows(
        _ wsRows: [WindowServerWindowRow],
        for app: AppSnapshot,
        cgBoundsByWid: [CGWindowID: WindowRect],
        minimumWindowSize: Double
    ) -> [WindowServerWindowRow] {
        wsRows.filter { row in
            guard row.pid == app.pid else { return false }
            let input = WindowCandidateInput(
                windowID: row.windowID,
                pid: row.pid,
                level: row.level,
                parentWindowID: row.parentWindowID,
                isDocumentSurface: row.isDocumentSurface,
                isOrderedIn: row.isOrderedIn,
                isMinimizedTag: row.isMinimizedTag,
                isHiddenAppTag: row.isHiddenAppTag,
                hasManagedDocumentTag: row.hasManagedDocumentTag,
                appIsHidden: app.isHidden,
                bounds: cgBoundsByWid[row.windowID]
            )
            return WindowCandidateFilter.shouldInclude(input, minimumWindowSize: minimumWindowSize)
        }
    }

    static func mapSpaceClassification(_ classification: SpaceClassification) -> WindowSpaceLocation {
        switch classification {
        case .currentDesktop:
            return .currentDesktop
        case .otherDesktop(let index):
            return .otherDesktop(index)
        case .fullscreen(let isCurrent):
            return .fullscreen(isCurrent: isCurrent)
        }
    }

    /// Fast per-app resolution: reads published AX windows, focused/main window, and reuses valid
    /// cached AX handles. Never performs remote-token probing.
    func resolveFast(
        app: AppSnapshot,
        wsRows: [WindowServerWindowRow],
        spaces: ManagedSpacesSnapshot,
        cgBoundsByWid: [CGWindowID: WindowRect],
        filterConfig: WindowFilterConfig
    ) -> AppResolutionResult {
        let appElement = AXUIElementCreateApplication(app.pid)
        AXUtilities.setTimeout(appElement, seconds: 0.25)

        var elementByWid: [CGWindowID: AXUIElement] = [:]
        var apiDisabled = false
        var appUnresponsive = false

        // 1. Read published AX windows (+ focused/main window) first so an unresponsive/frozen app
        // is detected immediately without burning extra timeouts on cached handles.
        let (winErr, axWindows) = AXUtilities.copyElementArray(appElement, attribute: kAXWindowsAttribute)
        if winErr == .apiDisabled {
            apiDisabled = true
        } else if winErr == .cannotComplete {
            appUnresponsive = true
        }
        for el in axWindows {
            if let wid = bridge.windowID(for: el), elementByWid[wid] == nil {
                elementByWid[wid] = el
            }
        }

        var focusedWid: CGWindowID?
        if !apiDisabled && !appUnresponsive {
            let (focusErr, focusedEl) = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute)
            if focusErr == .apiDisabled { apiDisabled = true }
            if focusErr == .cannotComplete { appUnresponsive = true }
            if let focusedEl, let wid = bridge.windowID(for: focusedEl) {
                if elementByWid[wid] == nil { elementByWid[wid] = focusedEl }
                if app.isActive { focusedWid = wid }
            }
        }

        if !apiDisabled && !appUnresponsive {
            let (mainErr, mainEl) = AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute)
            if mainErr == .apiDisabled { apiDisabled = true }
            if mainErr == .cannotComplete { appUnresponsive = true }
            if let mainEl, let wid = bridge.windowID(for: mainEl) {
                if elementByWid[wid] == nil { elementByWid[wid] = mainEl }
                if app.isActive && focusedWid == nil { focusedWid = wid }
            }
        }

        // 2. Reuse already-cached AX elements if still valid (skip when app is currently unresponsive).
        let wsWidSet = Set(wsRows.map(\.windowID))
        if !apiDisabled && !appUnresponsive {
            for (_, handle) in registry.handles(forPID: app.pid) {
                if let wid = handle.windowNumber, wsWidSet.contains(wid), elementByWid[wid] == nil {
                    AXUtilities.setTimeout(handle.element, seconds: 0.12)
                    if bridge.windowID(for: handle.element) == wid {
                        elementByWid[wid] = handle.element
                    }
                }
            }
        }

        // 3. Build metadata for resolved windows and emit UnresolvedWindowCandidate for missing handles.
        let wsRowByWid = Dictionary(wsRows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var orderedWidsToEmit = wsRows.map(\.windowID)

        for (wid, el) in elementByWid where wsRowByWid[wid] == nil {
            AXUtilities.setTimeout(el, seconds: 0.12)
            if AXUtilities.copyBool(el, attribute: kAXMinimizedAttribute) == true {
                orderedWidsToEmit.append(wid)
            }
        }

        var resolvedWindows: [WindowMetadata] = []
        var resolvedElements: [(WindowID, AXUIElement)] = []
        var unresolvedCandidates: [UnresolvedWindowCandidate] = []
        var focusedWindowID: WindowID?

        for wid in orderedWidsToEmit {
            let windowID = WindowID(UInt64(wid))
            let row = wsRowByWid[wid]
            let spaceIDs = row?.spaceIDs ?? (bridge.spaces(for: wid) ?? [])
            let spaceLocation = Self.mapSpaceClassification(spaces.classify(spaceIDs: spaceIDs))
            let isFullscreen: Bool
            if case .fullscreen = spaceLocation { isFullscreen = true } else { isFullscreen = false }

            guard let el = elementByWid[wid] else {
                unresolvedCandidates.append(UnresolvedWindowCandidate(
                    windowID: windowID,
                    windowNumber: UInt32(wid),
                    spaceLocation: spaceLocation,
                    isFullscreen: isFullscreen,
                    isMinimized: row?.isMinimizedTag ?? false,
                    isAppHidden: row?.isHiddenAppTag ?? false,
                    frame: cgBoundsByWid[wid],
                    hasWSRow: row != nil
                ))
                continue
            }

            guard let metadata = buildMetadata(
                for: el,
                wid: wid,
                app: app,
                row: row,
                spaceLocation: spaceLocation,
                isFullscreen: isFullscreen,
                cgBoundsByWid: cgBoundsByWid
            ) else {
                continue
            }

            resolvedWindows.append(metadata)
            resolvedElements.append((windowID, el))

            if let focusedWid, focusedWid == wid && WindowFilter.shouldInclude(metadata, config: filterConfig) {
                focusedWindowID = windowID
            }
        }

        let observedWSWindowIDs = Set(wsRows.map { WindowID(UInt64($0.windowID)) })
        // Fast pass never performs remote-token probing.
        return AppResolutionResult(
            pid: app.pid,
            resolvedWindows: resolvedWindows,
            resolvedElements: resolvedElements,
            unresolvedCandidates: unresolvedCandidates,
            observedWSWindowIDs: observedWSWindowIDs,
            focusedID: focusedWindowID,
            apiDisabled: apiDisabled,
            appUnresponsive: appUnresponsive,
            probeOutcome: nil,
            probeNextCursor: nil,
            isIncrementalProbe: false,
            probedWindowIDs: []
        )
    }

    func buildMetadata(
        for el: AXUIElement,
        wid: CGWindowID,
        app: AppSnapshot,
        row: WindowServerWindowRow?,
        spaceLocation: WindowSpaceLocation,
        isFullscreen: Bool,
        cgBoundsByWid: [CGWindowID: WindowRect]
    ) -> WindowMetadata? {
        AXUtilities.setTimeout(el, seconds: 0.15)

        let role = AXUtilities.copyString(el, attribute: kAXRoleAttribute)
        guard role == kAXWindowRole else { return nil }

        let subrole = AXUtilities.copyString(el, attribute: kAXSubroleAttribute)
        if let subrole, !subrole.isEmpty, !WindowFilter.allowedSubroles.contains(subrole) {
            return nil
        }

        let title = AXUtilities.copyString(el, attribute: kAXTitleAttribute) ?? ""
        let axMinimized = AXUtilities.copyBool(el, attribute: kAXMinimizedAttribute)
        let isMinimized = axMinimized ?? (row?.isMinimizedTag ?? false)
        let isAppHidden = app.isHidden || (row?.isHiddenAppTag ?? false)

        let frame: WindowRect
        if let cgRect = cgBoundsByWid[wid] {
            frame = cgRect
        } else if isMinimized || isAppHidden {
            frame = .zero
        } else {
            let origin = AXUtilities.copyCGPoint(el, attribute: kAXPositionAttribute) ?? .zero
            let size = AXUtilities.copyCGSize(el, attribute: kAXSizeAttribute) ?? .zero
            frame = WindowRect(
                x: Double(origin.x),
                y: Double(origin.y),
                width: Double(size.width),
                height: Double(size.height)
            )
        }

        return WindowMetadata(
            id: WindowID(UInt64(wid)),
            windowNumber: UInt32(wid),
            pid: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            appName: app.localizedName,
            title: title,
            role: role,
            subrole: subrole,
            isMinimized: isMinimized,
            isFullScreen: isFullscreen,
            frame: frame,
            isOnCurrentSpace: spaceLocation.isOnCurrentSpace,
            isAppHidden: isAppHidden,
            spaceLocation: spaceLocation,
            isProvisional: false
        )
    }

    func buildSingleWindowMetadata(
        for windowElement: AXUIElement,
        app: AppSnapshot,
        minimumWindowSize: Double = 60.0
    ) -> WindowMetadata? {
        AXUtilities.setTimeout(windowElement)

        let role = AXUtilities.copyString(windowElement, attribute: kAXRoleAttribute)
        guard role == kAXWindowRole else { return nil }

        let subrole = AXUtilities.copyString(windowElement, attribute: kAXSubroleAttribute)
        if let subrole, !subrole.isEmpty, !WindowFilter.allowedSubroles.contains(subrole) {
            return nil
        }

        let title = AXUtilities.copyString(windowElement, attribute: kAXTitleAttribute) ?? ""
        let isMinimized = AXUtilities.copyBool(windowElement, attribute: kAXMinimizedAttribute) ?? false

        if bridge.isFullModeAvailable, let wid = bridge.windowID(for: windowElement) {
            let frame: WindowRect
            if isMinimized || app.isHidden {
                frame = .zero
            } else {
                let origin = AXUtilities.copyCGPoint(windowElement, attribute: kAXPositionAttribute) ?? .zero
                let size = AXUtilities.copyCGSize(windowElement, attribute: kAXSizeAttribute) ?? .zero
                frame = WindowRect(
                    x: Double(origin.x),
                    y: Double(origin.y),
                    width: Double(size.width),
                    height: Double(size.height)
                )
            }

            // Item 8: Run AX event windows through the exact same WindowCandidateFilter as
            // reconciliation so background native tabs and ordered-out surfaces never enter via events.
            if let wsRow = bridge.windowRow(for: wid) {
                let candidate = WindowCandidateInput(
                    windowID: wsRow.windowID,
                    pid: wsRow.pid,
                    level: wsRow.level,
                    parentWindowID: wsRow.parentWindowID,
                    isDocumentSurface: wsRow.isDocumentSurface,
                    isOrderedIn: wsRow.isOrderedIn,
                    isMinimizedTag: wsRow.isMinimizedTag || isMinimized,
                    isHiddenAppTag: wsRow.isHiddenAppTag,
                    hasManagedDocumentTag: wsRow.hasManagedDocumentTag,
                    appIsHidden: app.isHidden,
                    bounds: (frame == .zero) ? nil : frame
                )
                guard WindowCandidateFilter.shouldInclude(candidate, minimumWindowSize: minimumWindowSize) else {
                    return nil
                }
            }

            let windowID = registry.register(element: windowElement, pid: app.pid, windowNumber: wid)
            let spaceLocation: WindowSpaceLocation
            if let spaces = bridge.managedSpaces(), let sids = bridge.spaces(for: wid) {
                spaceLocation = Self.mapSpaceClassification(spaces.classify(spaceIDs: sids))
            } else {
                spaceLocation = .currentDesktop
            }
            let isFullscreen: Bool
            if case .fullscreen = spaceLocation { isFullscreen = true } else { isFullscreen = false }

            return WindowMetadata(
                id: windowID,
                windowNumber: UInt32(wid),
                pid: app.pid,
                bundleIdentifier: app.bundleIdentifier,
                appName: app.localizedName,
                title: title,
                role: role,
                subrole: subrole,
                isMinimized: isMinimized,
                isFullScreen: isFullscreen,
                frame: frame,
                isOnCurrentSpace: spaceLocation.isOnCurrentSpace,
                isAppHidden: app.isHidden,
                spaceLocation: spaceLocation
            )
        }

        let spaceSnapshot = CGWindowSpaceSnapshot.capture()
        var used = Set<Int>()
        var zSortable: [(WindowID, Int)] = []
        return buildFallbackMetadata(
            for: windowElement,
            app: app,
            spaceSnapshot: spaceSnapshot,
            usedZIndices: &used,
            zSortable: &zSortable
        )
    }

    // MARK: - Public-API Fallback Enumeration

    func enumerateWindowsFallback(
        for app: AppSnapshot,
        spaceSnapshot: CGWindowSpaceSnapshot,
        usedZIndices: inout Set<Int>,
        zSortable: inout [(WindowID, Int)],
        onAPIDisabled: () -> Void,
        subscribeWindow: (pid_t, WindowID, AXUIElement) -> Void
    ) -> ([WindowMetadata], WindowID?) {
        let appElement = AXUIElementCreateApplication(app.pid)
        AXUtilities.setTimeout(appElement)

        let (err, axWindows) = AXUtilities.copyElementArray(appElement, attribute: kAXWindowsAttribute)
        if err == .apiDisabled {
            onAPIDisabled()
            return ([], nil)
        }
        guard err == .success else { return ([], nil) }

        var focusedElement: AXUIElement?
        if app.isActive {
            let (_, focused) = AXUtilities.copyElement(appElement, attribute: kAXFocusedWindowAttribute)
            focusedElement = focused ?? AXUtilities.copyElement(appElement, attribute: kAXMainWindowAttribute).1
        }

        var results: [WindowMetadata] = []
        var focusedID: WindowID?

        for windowElement in axWindows {
            if let metadata = buildFallbackMetadata(
                for: windowElement,
                app: app,
                spaceSnapshot: spaceSnapshot,
                usedZIndices: &usedZIndices,
                zSortable: &zSortable
            ) {
                subscribeWindow(app.pid, metadata.id, windowElement)
                results.append(metadata)
                if let focusedElement, CFEqual(windowElement, focusedElement) {
                    focusedID = metadata.id
                }
            }
        }
        return (results, focusedID)
    }

    private func buildFallbackMetadata(
        for windowElement: AXUIElement,
        app: AppSnapshot,
        spaceSnapshot: CGWindowSpaceSnapshot,
        usedZIndices: inout Set<Int>,
        zSortable: inout [(WindowID, Int)]
    ) -> WindowMetadata? {
        AXUtilities.setTimeout(windowElement)

        let role = AXUtilities.copyString(windowElement, attribute: kAXRoleAttribute)
        guard role == kAXWindowRole else { return nil }

        let subrole = AXUtilities.copyString(windowElement, attribute: kAXSubroleAttribute)
        if let subrole, !subrole.isEmpty, !WindowFilter.allowedSubroles.contains(subrole) {
            return nil
        }

        let title = AXUtilities.copyString(windowElement, attribute: kAXTitleAttribute) ?? ""
        let isMinimized = AXUtilities.copyBool(windowElement, attribute: kAXMinimizedAttribute) ?? false

        let frame: WindowRect
        if isMinimized {
            frame = .zero
        } else {
            let origin = AXUtilities.copyCGPoint(windowElement, attribute: kAXPositionAttribute) ?? .zero
            let size = AXUtilities.copyCGSize(windowElement, attribute: kAXSizeAttribute) ?? .zero
            frame = WindowRect(
                x: Double(origin.x),
                y: Double(origin.y),
                width: Double(size.width),
                height: Double(size.height)
            )
        }

        let id = registry.id(for: windowElement, pid: app.pid)
        let isOnCurrentSpace: Bool
        if isMinimized {
            isOnCurrentSpace = false
        } else if let zIndex = spaceSnapshot.matchOnScreenZIndex(
            pid: app.pid,
            frame: frame,
            usedZIndices: &usedZIndices
        ) {
            isOnCurrentSpace = true
            zSortable.append((id, zIndex))
        } else {
            isOnCurrentSpace = false
        }

        return WindowMetadata(
            id: id,
            windowNumber: nil,
            pid: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            appName: app.localizedName,
            title: title,
            role: role,
            subrole: subrole,
            isMinimized: isMinimized,
            isFullScreen: false,
            frame: frame,
            isOnCurrentSpace: isOnCurrentSpace,
            isAppHidden: app.isHidden,
            spaceLocation: .currentDesktop
        )
    }
}
