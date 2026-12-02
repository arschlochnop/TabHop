import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import os
import TabHopCore

/// Dynamic (`dlopen`/`dlsym`) implementation of `WindowServerBridge`.
/// No private frameworks are linked at build time; missing symbols or runtime errors
/// gracefully mark full mode unavailable instead of crashing.
public final class PrivateWindowServerBridge: WindowServerBridge, @unchecked Sendable {
    private typealias MainConnectionIDFn = @convention(c) () -> UInt32
    private typealias CopyManagedDisplaySpacesFn = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private typealias CopySpacesForWindowsFn = @convention(c) (UInt32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias CopyWindowsWithOptionsAndTagsFn = @convention(c) (
        UInt32, UInt32, CFArray, UInt32, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>
    ) -> Unmanaged<CFArray>?
    private typealias SLSWindowQueryWindowsFn = @convention(c) (UInt32, CFArray, UInt32) -> Unmanaged<CFTypeRef>?
    private typealias SLSWindowQueryResultCopyWindowsFn = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias SLSWindowIteratorAdvanceFn = @convention(c) (CFTypeRef) -> Bool
    private typealias SLSWindowIteratorGetWindowIDFn = @convention(c) (CFTypeRef) -> CGWindowID
    private typealias SLSWindowIteratorGetPIDFn = @convention(c) (CFTypeRef) -> pid_t
    private typealias SLSWindowIteratorGetLevelFn = @convention(c) (CFTypeRef) -> Int32
    private typealias SLSWindowIteratorGetParentIDFn = @convention(c) (CFTypeRef) -> CGWindowID
    private typealias SLSWindowIteratorGetTagsFn = @convention(c) (CFTypeRef) -> UInt64
    private typealias SLSWindowIteratorGetAttributesFn = @convention(c) (CFTypeRef) -> UInt64
    private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias AXCreateWithRemoteTokenFn = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SetFrontProcessWithOptionsFn = @convention(c) (
        UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32
    ) -> CGError
    private typealias PostEventRecordToFn = @convention(c) (
        UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>
    ) -> CGError

    private struct Symbols: @unchecked Sendable {
        let mainConnectionID: MainConnectionIDFn
        let copyManagedDisplaySpaces: CopyManagedDisplaySpacesFn
        let copySpacesForWindows: CopySpacesForWindowsFn
        let copyWindowsWithOptionsAndTags: CopyWindowsWithOptionsAndTagsFn
        let windowQueryWindows: SLSWindowQueryWindowsFn
        let windowQueryResultCopyWindows: SLSWindowQueryResultCopyWindowsFn
        let windowIteratorAdvance: SLSWindowIteratorAdvanceFn
        let windowIteratorGetWindowID: SLSWindowIteratorGetWindowIDFn
        let windowIteratorGetPID: SLSWindowIteratorGetPIDFn
        let windowIteratorGetLevel: SLSWindowIteratorGetLevelFn
        let windowIteratorGetParentID: SLSWindowIteratorGetParentIDFn
        let windowIteratorGetTags: SLSWindowIteratorGetTagsFn
        let windowIteratorGetAttributes: SLSWindowIteratorGetAttributesFn
        let axGetWindow: AXGetWindowFn
        let axCreateWithRemoteToken: AXCreateWithRemoteTokenFn
        let getProcessForPID: GetProcessForPIDFn
        let setFrontProcessWithOptions: SetFrontProcessWithOptionsFn
        let postEventRecordTo: PostEventRecordToFn
    }

    private static let consecutiveFailureThreshold = 5

    private let symbols: Symbols?
    private let connectionID: UInt32
    private let healthLock: OSAllocatedUnfairLock<FullModeHealthTracker>
    private let onAvailabilityChanged: (@Sendable (Bool) -> Void)?

    public init(onAvailabilityChanged: (@Sendable (Bool) -> Void)? = nil) {
        self.onAvailabilityChanged = onAvailabilityChanged

        let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let appServices = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
            RTLD_LAZY
        )
        let defaultHandle = dlopen(nil, RTLD_LAZY)

        func load<T>(_ primary: UnsafeMutableRawPointer?, _ names: [String], as type: T.Type) -> T? {
            for name in names {
                if let primary, let ptr = dlsym(primary, name) {
                    return unsafeBitCast(ptr, to: T.self)
                }
                if let defaultHandle, let ptr = dlsym(defaultHandle, name) {
                    return unsafeBitCast(ptr, to: T.self)
                }
            }
            return nil
        }

        if let mainConn = load(skyLight, ["SLSMainConnectionID", "CGSMainConnectionID"], as: MainConnectionIDFn.self),
           let copyDispSpaces = load(skyLight, ["SLSCopyManagedDisplaySpaces", "CGSCopyManagedDisplaySpaces"], as: CopyManagedDisplaySpacesFn.self),
           let copyWinSpaces = load(skyLight, ["SLSCopySpacesForWindows", "CGSCopySpacesForWindows"], as: CopySpacesForWindowsFn.self),
           let copyWinTags = load(skyLight, ["SLSCopyWindowsWithOptionsAndTags", "CGSCopyWindowsWithOptionsAndTags"], as: CopyWindowsWithOptionsAndTagsFn.self),
           let qWin = load(skyLight, ["SLSWindowQueryWindows"], as: SLSWindowQueryWindowsFn.self),
           let qRes = load(skyLight, ["SLSWindowQueryResultCopyWindows"], as: SLSWindowQueryResultCopyWindowsFn.self),
           let itAdv = load(skyLight, ["SLSWindowIteratorAdvance"], as: SLSWindowIteratorAdvanceFn.self),
           let itWid = load(skyLight, ["SLSWindowIteratorGetWindowID"], as: SLSWindowIteratorGetWindowIDFn.self),
           let itPid = load(skyLight, ["SLSWindowIteratorGetPID"], as: SLSWindowIteratorGetPIDFn.self),
           let itLvl = load(skyLight, ["SLSWindowIteratorGetLevel"], as: SLSWindowIteratorGetLevelFn.self),
           let itPar = load(skyLight, ["SLSWindowIteratorGetParentID"], as: SLSWindowIteratorGetParentIDFn.self),
           let itTags = load(skyLight, ["SLSWindowIteratorGetTags"], as: SLSWindowIteratorGetTagsFn.self),
           let itAttr = load(skyLight, ["SLSWindowIteratorGetAttributes"], as: SLSWindowIteratorGetAttributesFn.self),
           let axWid = load(appServices, ["_AXUIElementGetWindow"], as: AXGetWindowFn.self),
           let axRemote = load(appServices, ["_AXUIElementCreateWithRemoteToken"], as: AXCreateWithRemoteTokenFn.self),
           let getPSN = load(appServices, ["GetProcessForPID"], as: GetProcessForPIDFn.self),
           let setFront = load(skyLight, ["_SLPSSetFrontProcessWithOptions"], as: SetFrontProcessWithOptionsFn.self),
           let postEvent = load(skyLight, ["SLPSPostEventRecordTo"], as: PostEventRecordToFn.self)
        {
            let cid = mainConn()
            if cid != 0 {
                self.symbols = Symbols(
                    mainConnectionID: mainConn,
                    copyManagedDisplaySpaces: copyDispSpaces,
                    copySpacesForWindows: copyWinSpaces,
                    copyWindowsWithOptionsAndTags: copyWinTags,
                    windowQueryWindows: qWin,
                    windowQueryResultCopyWindows: qRes,
                    windowIteratorAdvance: itAdv,
                    windowIteratorGetWindowID: itWid,
                    windowIteratorGetPID: itPid,
                    windowIteratorGetLevel: itLvl,
                    windowIteratorGetParentID: itPar,
                    windowIteratorGetTags: itTags,
                    windowIteratorGetAttributes: itAttr,
                    axGetWindow: axWid,
                    axCreateWithRemoteToken: axRemote,
                    getProcessForPID: getPSN,
                    setFrontProcessWithOptions: setFront,
                    postEventRecordTo: postEvent
                )
                self.connectionID = cid
                self.healthLock = OSAllocatedUnfairLock(
                    initialState: FullModeHealthTracker(
                        hasRequiredSymbols: true,
                        failureThreshold: Self.consecutiveFailureThreshold
                    )
                )
                return
            }
        }

        self.symbols = nil
        self.connectionID = 0
        self.healthLock = OSAllocatedUnfairLock(
            initialState: FullModeHealthTracker(
                hasRequiredSymbols: false,
                failureThreshold: Self.consecutiveFailureThreshold
            )
        )
    }

    public var hasRequiredSymbols: Bool {
        symbols != nil
    }

    public var isFullModeAvailable: Bool {
        healthLock.withLock { $0.isFullModeActive }
    }

    private func recordSuccess(for endpoint: FullModeHealthTracker.Endpoint) {
        let recovered = healthLock.withLock { $0.recordSuccess(for: endpoint) }
        if recovered {
            onAvailabilityChanged?(true)
        }
    }

    private func recordFailure(for endpoint: FullModeHealthTracker.Endpoint) {
        let degradedNow = healthLock.withLock { $0.recordFailure(for: endpoint) }
        if degradedNow {
            onAvailabilityChanged?(false)
        }
    }

    public func managedSpaces() -> ManagedSpacesSnapshot? {
        guard let symbols else { return nil }
        guard let rawDisplays = symbols.copyManagedDisplaySpaces(connectionID)?.takeRetainedValue() as? [[String: Any]],
              !rawDisplays.isEmpty
        else {
            recordFailure(for: .managedSpaces)
            return nil
        }

        recordSuccess(for: .managedSpaces)

        var spacesByID: [UInt64: ManagedSpaceInfo] = [:]
        var allSpaceIDs: [UInt64] = []
        var activeSpaceIDs = Set<UInt64>()
        var desktopCounter = 0

        for disp in rawDisplays {
            let dispID = (disp["Display Identifier"] as? String) ?? "Main"
            let currentSpaceDict = disp["Current Space"] as? [String: Any]
            let currentSID = (currentSpaceDict?["id64"] as? NSNumber)?.uint64Value ?? 0
            if currentSID != 0 {
                activeSpaceIDs.insert(currentSID)
            }

            let spacesList = (disp["Spaces"] as? [[String: Any]]) ?? []
            for sp in spacesList {
                guard let sid = (sp["id64"] as? NSNumber)?.uint64Value, sid != 0 else { continue }
                let spaceType = (sp["type"] as? Int) ?? 0
                let isFullscreen = (spaceType == 4)
                let desktopIndex: Int?
                if spaceType == 0 {
                    desktopCounter += 1
                    desktopIndex = desktopCounter
                } else {
                    desktopIndex = nil
                }

                let info = ManagedSpaceInfo(
                    spaceID: sid,
                    displayIdentifier: dispID,
                    desktopIndex: desktopIndex,
                    isFullscreen: isFullscreen,
                    isCurrentOnDisplay: sid == currentSID
                )
                spacesByID[sid] = info
                allSpaceIDs.append(sid)
            }
        }

        return ManagedSpacesSnapshot(
            spacesByID: spacesByID,
            allSpaceIDs: allSpaceIDs,
            activeSpaceIDs: activeSpaceIDs
        )
    }

    public func allSpaceWindowRows(spaces: ManagedSpacesSnapshot) -> [WindowServerWindowRow]? {
        guard let symbols else { return nil }
        guard !spaces.allSpaceIDs.isEmpty else { return [] }

        var setTags: UInt64 = 0
        var clearTags: UInt64 = 0
        let cfSpaces = spaces.allSpaceIDs.map { NSNumber(value: $0) } as CFArray
        guard let rawWids = symbols.copyWindowsWithOptionsAndTags(
            connectionID,
            0,
            cfSpaces,
            0x7,
            &setTags,
            &clearTags
        )?.takeRetainedValue() as? [NSNumber] else {
            recordFailure(for: .allSpaceWindowRows)
            return nil
        }

        // Deduplicate while preserving WindowServer Z-order.
        var orderedWids: [CGWindowID] = []
        var zOrderByWid: [CGWindowID: Int] = [:]
        orderedWids.reserveCapacity(rawWids.count)
        for num in rawWids {
            let wid = CGWindowID(num.uint32Value)
            if zOrderByWid[wid] == nil {
                zOrderByWid[wid] = orderedWids.count
                orderedWids.append(wid)
            }
        }
        guard !orderedWids.isEmpty else {
            recordSuccess(for: .allSpaceWindowRows)
            return []
        }

        let cfWids = orderedWids.map { NSNumber(value: $0) } as CFArray
        guard let queryResult = symbols.windowQueryWindows(connectionID, cfWids, 0)?.takeRetainedValue(),
              let iterator = symbols.windowQueryResultCopyWindows(queryResult)?.takeRetainedValue()
        else {
            recordFailure(for: .allSpaceWindowRows)
            return nil
        }

        recordSuccess(for: .allSpaceWindowRows)

        var rows: [WindowServerWindowRow] = []
        rows.reserveCapacity(orderedWids.count)

        while symbols.windowIteratorAdvance(iterator) {
            let wid = symbols.windowIteratorGetWindowID(iterator)
            guard let zIndex = zOrderByWid[wid] else { continue }
            let pid = symbols.windowIteratorGetPID(iterator)
            let level = symbols.windowIteratorGetLevel(iterator)
            let parentWid = symbols.windowIteratorGetParentID(iterator)
            let tags = symbols.windowIteratorGetTags(iterator)
            let attributes = symbols.windowIteratorGetAttributes(iterator)

            let spaceIDs = self.spaces(for: wid) ?? []
            rows.append(WindowServerWindowRow(
                windowID: wid,
                pid: pid,
                level: level,
                parentWindowID: parentWid,
                tags: tags,
                attributes: attributes,
                spaceIDs: spaceIDs,
                zIndex: zIndex
            ))
        }

        rows.sort { $0.zIndex < $1.zIndex }
        return rows
    }

    public func windowRow(for windowID: CGWindowID) -> WindowServerWindowRow? {
        guard let symbols, isFullModeAvailable, windowID != 0 else { return nil }
        let cfWids = [NSNumber(value: windowID)] as CFArray
        guard let queryResult = symbols.windowQueryWindows(connectionID, cfWids, 0)?.takeRetainedValue(),
              let iterator = symbols.windowQueryResultCopyWindows(queryResult)?.takeRetainedValue()
        else {
            return nil
        }

        while symbols.windowIteratorAdvance(iterator) {
            let wid = symbols.windowIteratorGetWindowID(iterator)
            guard wid == windowID else { continue }
            let pid = symbols.windowIteratorGetPID(iterator)
            let level = symbols.windowIteratorGetLevel(iterator)
            let parentWid = symbols.windowIteratorGetParentID(iterator)
            let tags = symbols.windowIteratorGetTags(iterator)
            let attributes = symbols.windowIteratorGetAttributes(iterator)
            let spaceIDs = self.spaces(for: wid) ?? []
            return WindowServerWindowRow(
                windowID: wid,
                pid: pid,
                level: level,
                parentWindowID: parentWid,
                tags: tags,
                attributes: attributes,
                spaceIDs: spaceIDs,
                zIndex: 0
            )
        }
        return nil
    }

    public func spaces(for windowID: CGWindowID) -> [UInt64]? {
        guard let symbols, isFullModeAvailable else { return nil }
        let arr = [NSNumber(value: windowID)] as CFArray
        guard let rawSpaces = symbols.copySpacesForWindows(connectionID, 7, arr)?.takeRetainedValue() as? [NSNumber] else {
            return nil
        }
        return rawSpaces.map(\.uint64Value)
    }

    public func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let symbols, isFullModeAvailable else { return nil }
        var wid: CGWindowID = 0
        let err = symbols.axGetWindow(element, &wid)
        guard err == .success, wid != 0 else { return nil }
        return wid
    }

    public func resolveMissingAXElements(
        pid: pid_t,
        missingWindowIDs: Set<CGWindowID>,
        startElementID: UInt64,
        timeBudgetSeconds: TimeInterval
    ) -> RemoteTokenScanResult {
        guard let symbols, isFullModeAvailable, !missingWindowIDs.isEmpty else {
            return RemoteTokenScanResult(found: [:], nextElementID: startElementID)
        }

        // Reuse one 20-byte remote token buffer: pid(4) + 0(4) + "coco"(4) + elementID(8).
        guard let tokenData = CFDataCreateMutable(kCFAllocatorDefault, 20) else {
            return RemoteTokenScanResult(found: [:], nextElementID: startElementID)
        }
        CFDataSetLength(tokenData, 20)
        guard let ptr = CFDataGetMutableBytePtr(tokenData) else {
            return RemoteTokenScanResult(found: [:], nextElementID: startElementID)
        }
        memset(ptr, 0, 20)
        var pidField = pid
        memcpy(ptr, &pidField, 4)
        var magic: UInt32 = 0x636f636f
        memcpy(ptr + 8, &magic, 4)

        var remaining = missingWindowIDs
        var found: [CGWindowID: AXUIElement] = [:]
        found.reserveCapacity(missingWindowIDs.count)

        let deadline = CFAbsoluteTimeGetCurrent() + max(0.02, timeBudgetSeconds)
        // Scan a single forward span [startElementID, startElementID + maxSweepSpan) without
        // wrap-around so cumulative coverage advances monotonically across passes.
        let maxSweepSpan: UInt64 = 3_072
        var cursor = startElementID
        var stopReason: RemoteTokenScanStopReason = .spanCompleted

        func scanRange(_ range: Range<UInt64>, updateCursor: Bool) -> Bool {
            for eid in range {
                // Check deadline on EVERY iteration so a hung app cannot stretch one pass past budget.
                if CFAbsoluteTimeGetCurrent() >= deadline {
                    if updateCursor { cursor = eid }
                    stopReason = .timeBudgetReached
                    return false
                }
                var idField = eid
                memcpy(ptr + 12, &idField, 8)
                guard let candidate = symbols.axCreateWithRemoteToken(tokenData)?.takeRetainedValue() else {
                    continue
                }
                AXUIElementSetMessagingTimeout(candidate, 0.08)
                var wid: CGWindowID = 0
                let widErr = symbols.axGetWindow(candidate, &wid)
                if widErr == .cannotComplete {
                    if updateCursor { cursor = eid }
                    stopReason = .appUnresponsive
                    return false
                }
                if widErr == .apiDisabled {
                    if updateCursor { cursor = eid }
                    stopReason = .apiDisabled
                    return false
                }
                guard widErr == .success, remaining.contains(wid) else {
                    continue
                }
                var roleValue: CFTypeRef?
                let roleErr = AXUIElementCopyAttributeValue(candidate, kAXRoleAttribute as CFString, &roleValue)
                if roleErr == .cannotComplete {
                    if updateCursor { cursor = eid }
                    stopReason = .appUnresponsive
                    return false
                }
                if roleErr == .apiDisabled {
                    if updateCursor { cursor = eid }
                    stopReason = .apiDisabled
                    return false
                }

                // Remote tokens for Electron/Qt/SwiftUI apps frequently hit a child element
                // (AXGroup / AXButton / AXMenuButton) inside the target window long before hitting
                // the AXWindow itself. Ascending via kAXWindowAttribute / kAXParentAttribute
                // resolves the owning AXWindow immediately (~20ms instead of exhausting budget).
                let resolvedWindow: AXUIElement?
                if roleErr == .success, (roleValue as? String) == kAXWindowRole {
                    resolvedWindow = candidate
                } else {
                    resolvedWindow = resolveOwningAXWindow(
                        from: candidate,
                        expectedWindowID: wid,
                        axGetWindow: symbols.axGetWindow
                    )
                }

                guard let windowElement = resolvedWindow else {
                    continue
                }
                found[wid] = windowElement
                remaining.remove(wid)
                if remaining.isEmpty {
                    if updateCursor { cursor = eid &+ 1 }
                    stopReason = .foundAll
                    return true
                }
            }
            if updateCursor {
                cursor = range.upperBound
            }
            return false
        }

        // Fast-path: when starting above 512, quickly probe 0..<512 first because newly created
        // windows frequently occupy low element IDs. Never rewinds the main cursor.
        if startElementID > 512 {
            if scanRange(0..<512, updateCursor: false) {
                return RemoteTokenScanResult(
                    found: found,
                    nextElementID: startElementID,
                    stopReason: .foundAll
                )
            }
            if stopReason == .appUnresponsive || stopReason == .apiDisabled || stopReason == .timeBudgetReached {
                return RemoteTokenScanResult(
                    found: found,
                    nextElementID: startElementID,
                    stopReason: stopReason
                )
            }
        }

        let end = startElementID &+ maxSweepSpan
        stopReason = .spanCompleted
        if scanRange(startElementID..<end, updateCursor: true) || remaining.isEmpty {
            return RemoteTokenScanResult(
                found: found,
                nextElementID: cursor,
                stopReason: .foundAll
            )
        }

        return RemoteTokenScanResult(
            found: found,
            nextElementID: cursor,
            stopReason: stopReason
        )
    }

    private func resolveOwningAXWindow(
        from element: AXUIElement,
        expectedWindowID: CGWindowID,
        axGetWindow: AXGetWindowFn
    ) -> AXUIElement? {
        func verifyWindow(_ candidate: AXUIElement) -> AXUIElement? {
            AXUIElementSetMessagingTimeout(candidate, 0.08)
            var roleVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(candidate, kAXRoleAttribute as CFString, &roleVal) == .success,
                  (roleVal as? String) == kAXWindowRole
            else {
                return nil
            }
            var wWid: CGWindowID = 0
            guard axGetWindow(candidate, &wWid) == .success, wWid == expectedWindowID else {
                return nil
            }
            return candidate
        }

        var winVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winVal) == .success,
           let winVal,
           CFGetTypeID(winVal) == AXUIElementGetTypeID()
        {
            let winEl = unsafeDowncast(winVal, to: AXUIElement.self)
            if let verified = verifyWindow(winEl) {
                return verified
            }
        }

        var current = element
        for _ in 0..<8 {
            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentVal) == .success,
                  let parentVal,
                  CFGetTypeID(parentVal) == AXUIElementGetTypeID()
            else {
                break
            }
            let parent = unsafeDowncast(parentVal, to: AXUIElement.self)
            if let verified = verifyWindow(parent) {
                return verified
            }
            current = parent
        }
        return nil
    }

    public func focusWindow(pid: pid_t, windowID: CGWindowID, axElement: AXUIElement?) -> Bool {
        guard let symbols, isFullModeAvailable, windowID != 0 else { return false }

        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        guard symbols.getProcessForPID(pid, &psn) == noErr else {
            return false
        }

        // 0x200 = kCPSUserGenerated: marks activation as user-initiated so macOS switches Spaces/exits Fullscreen.
        let frontErr = symbols.setFrontProcessWithOptions(&psn, windowID, 0x200)

        // Allocate 0x100 zeroed bytes for the 0xf8-byte CGSEventRecord to guard against trailing reads.
        var bytes = [UInt8](repeating: 0, count: 0x100)
        bytes[0x04] = 0xF8
        bytes[0x3A] = 0x10
        var offContentPoint = CGPoint(x: 300_000, y: 300_000)
        memcpy(&bytes[0x10], &offContentPoint, MemoryLayout<CGPoint>.size)
        memcpy(&bytes[0x20], &offContentPoint, MemoryLayout<CGPoint>.size)
        var widField = windowID
        memcpy(&bytes[0x3C], &widField, MemoryLayout<CGWindowID>.size)

        bytes[0x08] = 0x01
        let e1 = symbols.postEventRecordTo(&psn, &bytes)
        bytes[0x08] = 0x02
        let e2 = symbols.postEventRecordTo(&psn, &bytes)

        if let axElement {
            AXUIElementSetMessagingTimeout(axElement, 0.35)
            _ = AXUIElementSetAttributeValue(axElement, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(axElement, kAXRaiseAction as CFString)
        }

        return frontErr == .success || e1 == .success || e2 == .success
    }
}
