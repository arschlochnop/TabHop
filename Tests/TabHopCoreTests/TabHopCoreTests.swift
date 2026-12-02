import XCTest
@testable import TabHopCore

private func makeWindow(
    id: UInt64,
    windowNumber: UInt32? = nil,
    pid: Int32 = 100,
    bundleID: String? = "com.example.app",
    appName: String = "Example",
    title: String = "Window",
    role: String? = "AXWindow",
    subrole: String? = "AXStandardWindow",
    isMinimized: Bool = false,
    isFullScreen: Bool = false,
    frame: WindowRect = WindowRect(x: 100, y: 100, width: 800, height: 600),
    isOnCurrentSpace: Bool = true,
    isAppHidden: Bool = false,
    spaceLocation: WindowSpaceLocation = .currentDesktop
) -> WindowMetadata {
    WindowMetadata(
        id: WindowID(id),
        windowNumber: windowNumber ?? UInt32(id),
        pid: pid,
        bundleIdentifier: bundleID,
        appName: appName,
        title: title,
        role: role,
        subrole: subrole,
        isMinimized: isMinimized,
        isFullScreen: isFullScreen,
        frame: frame,
        isOnCurrentSpace: isOnCurrentSpace,
        isAppHidden: isAppHidden,
        spaceLocation: spaceLocation
    )
}

final class WindowFilterTests: XCTestCase {
    func testStandardWindowIncluded() {
        let config = WindowFilterConfig(selfPID: 999)
        let window = makeWindow(id: 1, title: "Document.md")
        XCTAssertTrue(WindowFilter.shouldInclude(window, config: config))
    }

    func testExcludesSelfPID() {
        let config = WindowFilterConfig(selfPID: 42)
        let window = makeWindow(id: 1, pid: 42, title: "TabHop")
        XCTAssertFalse(WindowFilter.shouldInclude(window, config: config))
    }

    func testExcludesConfiguredBundleIDs() {
        let config = WindowFilterConfig(excludedBundleIDs: ["com.example.ignored"])
        let excluded = makeWindow(id: 1, bundleID: "com.example.ignored")
        let kept = makeWindow(id: 2, bundleID: "com.example.kept")
        XCTAssertFalse(WindowFilter.shouldInclude(excluded, config: config))
        XCTAssertTrue(WindowFilter.shouldInclude(kept, config: config))
    }

    func testMinimizedWindowToggle() {
        let minimized = makeWindow(
            id: 1,
            isMinimized: true,
            frame: .zero,
            isOnCurrentSpace: false
        )
        XCTAssertTrue(WindowFilter.shouldInclude(minimized, config: WindowFilterConfig(includeMinimized: true)))
        XCTAssertFalse(WindowFilter.shouldInclude(minimized, config: WindowFilterConfig(includeMinimized: false)))
    }

    func testFullModeIncludesOtherSpacesAndHiddenApps() {
        let fullConfig = WindowFilterConfig(includeMinimized: true, includeHiddenApps: true, includeOtherSpaces: true)
        let otherSpaceWin = makeWindow(id: 1, isOnCurrentSpace: false, spaceLocation: .otherDesktop(2))
        let otherFullscreenWin = makeWindow(id: 2, isFullScreen: true, isOnCurrentSpace: false, spaceLocation: .fullscreen(isCurrent: false))
        let hiddenAppWin = makeWindow(id: 3, frame: .zero, isOnCurrentSpace: false, isAppHidden: true)

        XCTAssertTrue(WindowFilter.shouldInclude(otherSpaceWin, config: fullConfig))
        XCTAssertTrue(WindowFilter.shouldInclude(otherFullscreenWin, config: fullConfig))
        XCTAssertTrue(WindowFilter.shouldInclude(hiddenAppWin, config: fullConfig))

        let fallbackConfig = WindowFilterConfig(includeMinimized: true, includeHiddenApps: false, includeOtherSpaces: false)
        XCTAssertFalse(WindowFilter.shouldInclude(otherSpaceWin, config: fallbackConfig))
        XCTAssertFalse(WindowFilter.shouldInclude(otherFullscreenWin, config: fallbackConfig))
        XCTAssertFalse(WindowFilter.shouldInclude(hiddenAppWin, config: fallbackConfig))
    }

    func testFiltersNonStandardWindows() {
        let config = WindowFilterConfig(minimumWindowSize: 60)

        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 1, role: "AXApplication"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 2, subrole: "AXFloatingWindow"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 3, subrole: "AXSystemDialog"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 4, subrole: "AXSheet"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 5, title: "   ", subrole: nil), config: config))
        XCTAssertTrue(WindowFilter.shouldInclude(makeWindow(id: 6, title: "SDL Game", subrole: nil), config: config))
        XCTAssertTrue(WindowFilter.shouldInclude(makeWindow(id: 7, title: "Preferences", subrole: "AXDialog"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 11, frame: WindowRect(x: 0, y: 0, width: 40, height: 300)), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 12, frame: WindowRect(x: 0, y: 0, width: 300, height: 20)), config: config))
    }

    func testDisplayTitleFallbackAndSpaceBadges() {
        let item = WindowItem(metadata: makeWindow(id: 1, appName: "Terminal", title: "  ", spaceLocation: .otherDesktop(2)))
        XCTAssertEqual(item.displayTitle, "Terminal")
        XCTAssertEqual(item.spaceBadgeText, "桌面 2")

        let fsItem = WindowItem(metadata: makeWindow(id: 2, spaceLocation: .fullscreen(isCurrent: false)))
        XCTAssertEqual(fsItem.spaceBadgeText, "全屏")

        let currentItem = WindowItem(metadata: makeWindow(id: 3, spaceLocation: .currentDesktop))
        XCTAssertNil(currentItem.spaceBadgeText)

        let minimizedOther = WindowItem(metadata: makeWindow(id: 4, isMinimized: true, spaceLocation: .otherDesktop(3)))
        XCTAssertNil(minimizedOther.spaceBadgeText)
    }
}

final class WindowListStoreTests: XCTestCase {
    func testInitialOrderAndPromotion() {
        var store = WindowListStore()
        let w1 = makeWindow(id: 1, pid: 10, title: "One")
        let w2 = makeWindow(id: 2, pid: 10, title: "Two")
        let w3 = makeWindow(id: 3, pid: 20, title: "Three")

        store.seedInitialWindows([w1, w2, w3], zOrderedIDs: [WindowID(3), WindowID(1), WindowID(2)])
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(3), WindowID(1), WindowID(2)])

        store.promoteToFront(WindowID(2), isOwnerAppActive: true)
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(2), WindowID(3), WindowID(1)])

        store.promoteToFront(WindowID(1), isOwnerAppActive: true)
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(2), WindowID(3)])
    }

    func testInactiveAppFocusChangeDoesNotHijackMRU() {
        var store = WindowListStore()
        store.seedInitialWindows(
            [
                makeWindow(id: 1, pid: 10, title: "Active App"),
                makeWindow(id: 2, pid: 20, title: "Background App"),
                makeWindow(id: 3, pid: 30, title: "Other App"),
            ],
            zOrderedIDs: [WindowID(1), WindowID(2), WindowID(3)]
        )

        // Background app emits a focus change while not active -> MRU must not change.
        store.promoteToFront(WindowID(3), isOwnerAppActive: false)
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(2), WindowID(3)])

        // Active app promotes -> moves to front.
        store.promoteToFront(WindowID(3), isOwnerAppActive: true)
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(3), WindowID(1), WindowID(2)])
    }

    func testMinimizedWindowsSortedToEnd() {
        var store = WindowListStore()
        let w1 = makeWindow(id: 1, title: "A")
        let w2 = makeWindow(id: 2, title: "B", isMinimized: true)
        let w3 = makeWindow(id: 3, title: "C")
        let w4 = makeWindow(id: 4, title: "D", isMinimized: true)

        store.seedInitialWindows([w1, w2, w3, w4], zOrderedIDs: [WindowID(1), WindowID(2), WindowID(3), WindowID(4)])
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(3), WindowID(2), WindowID(4)])

        store.updateMinimized(id: WindowID(1), isMinimized: true)
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(3), WindowID(1), WindowID(2), WindowID(4)])

        store.updateMinimized(id: WindowID(2), isMinimized: false)
        store.promoteToFront(WindowID(2))
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(2), WindowID(3), WindowID(1), WindowID(4)])
    }

    func testCleanupVanishedWindows() {
        var store = WindowListStore()
        store.seedInitialWindows(
            [
                makeWindow(id: 1, pid: 10, title: "A1"),
                makeWindow(id: 2, pid: 10, title: "A2"),
                makeWindow(id: 3, pid: 20, title: "B1"),
            ],
            zOrderedIDs: [WindowID(1), WindowID(2), WindowID(3)]
        )

        store.removeWindow(WindowID(2))
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(3)])

        store.removeAllWindows(forPID: 10)
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(3)])
        XCTAssertEqual(store.trackedCount, 1)
    }

    func testReconcilePreservesMRUOrderAndSpaceUpdates() {
        var store = WindowListStore()
        store.seedInitialWindows(
            [
                makeWindow(id: 1, pid: 10, title: "A"),
                makeWindow(id: 2, pid: 20, title: "B", spaceLocation: .otherDesktop(2)),
                makeWindow(id: 3, pid: 30, title: "C"),
            ],
            zOrderedIDs: [WindowID(1), WindowID(2), WindowID(3)]
        )
        store.promoteToFront(WindowID(3)) // MRU: 3, 1, 2

        store.reconcileAllWindows(
            [
                makeWindow(id: 2, pid: 20, title: "B-updated", spaceLocation: .fullscreen(isCurrent: false)),
                makeWindow(id: 3, pid: 30, title: "C"),
                makeWindow(id: 4, pid: 40, title: "D", spaceLocation: .otherDesktop(3)),
            ],
            zOrderedIDs: [WindowID(4), WindowID(2), WindowID(3)]
        )

        let items = store.orderedWindows()
        XCTAssertEqual(items.map(\.id), [WindowID(3), WindowID(2), WindowID(4)])
        XCTAssertEqual(items[1].title, "B-updated")
        XCTAssertEqual(items[1].spaceBadgeText, "全屏")
        XCTAssertEqual(items[2].spaceBadgeText, "桌面 3")
    }

    func testExcludedAppsAndHiddenToggleOnStore() {
        var store = WindowListStore(filterConfig: WindowFilterConfig(includeHiddenApps: false))
        store.seedInitialWindows(
            [
                makeWindow(id: 1, pid: 10, bundleID: "com.example.a", title: "A"),
                makeWindow(id: 2, pid: 20, bundleID: "com.example.b", title: "B"),
                makeWindow(id: 3, pid: 30, bundleID: "com.example.c", title: "C"),
            ],
            zOrderedIDs: [WindowID(1), WindowID(2), WindowID(3)]
        )

        store.filterConfig.excludedBundleIDs = ["com.example.b"]
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(3)])

        store.setAppHidden(pid: 10, isHidden: true)
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(3)])

        // Enabling includeHiddenApps immediately exposes hidden app windows.
        store.filterConfig.includeHiddenApps = true
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(3)])

        store.setAppHidden(pid: 10, isHidden: false)
        store.filterConfig.excludedBundleIDs = []
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(2), WindowID(3)])
    }
}

final class SwitcherSessionTests: XCTestCase {
    private func sampleItems(_ count: Int) -> [WindowItem] {
        (1...count).map { idx in
            WindowItem(
                id: WindowID(UInt64(idx)),
                pid: Int32(idx * 10),
                bundleIdentifier: "com.example.app\(idx)",
                appName: "App\(idx)",
                title: "Win\(idx)",
                isMinimized: false
            )
        }
    }

    func testSelectionMovementAndWrapAround() {
        var session = SwitcherSession()
        let items = sampleItems(3)

        let beginResult = session.begin(
            items: items,
            direction: .forward,
            quickTapEnabled: false,
            focusedContext: .known(items[0].id)
        )
        XCTAssertEqual(beginResult, .showPanel)
        XCTAssertEqual(session.selectedIndex, 1)
        XCTAssertEqual(session.selectedItem?.id, WindowID(2))

        XCTAssertEqual(session.step(.forward), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 2)

        XCTAssertEqual(session.step(.forward), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 0)

        XCTAssertEqual(session.step(.backward), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 2)

        XCTAssertEqual(session.commit(), .commit(items[2]))
        XCTAssertEqual(session.phase, .idle)
    }

    func testInitialSelectionChecksIfFirstItemIsReallyFocused() {
        var session = SwitcherSession()
        let items = sampleItems(3)

        // First item IS the currently focused window -> select second item (index 1).
        _ = session.begin(items: items, direction: .forward, quickTapEnabled: false, focusedContext: .known(items[0].id))
        XCTAssertEqual(session.selectedIndex, 1)
        _ = session.cancel()

        // First item is NOT the currently focused window (e.g. another window or excluded app focused) -> select index 0.
        _ = session.begin(items: items, direction: .forward, quickTapEnabled: false, focusedContext: .known(items[2].id))
        XCTAssertEqual(session.selectedIndex, 0)
        _ = session.cancel()

        // No focused window (e.g. Desktop focused) -> select index 0.
        _ = session.begin(items: items, direction: .forward, quickTapEnabled: false, focusedContext: .known(nil))
        XCTAssertEqual(session.selectedIndex, 0)
        _ = session.cancel()
    }

    func testBackwardBeginAndSingleWindow() {
        var session = SwitcherSession()
        let items = sampleItems(3)

        _ = session.begin(items: items, direction: .backward, quickTapEnabled: false, focusedContext: .known(items[0].id))
        XCTAssertEqual(session.selectedIndex, 2)
        _ = session.cancel()
        XCTAssertEqual(session.phase, .idle)

        let single = sampleItems(1)
        _ = session.begin(items: single, direction: .forward, quickTapEnabled: false, focusedContext: .known(single[0].id))
        XCTAssertEqual(session.selectedIndex, 0)
        XCTAssertEqual(session.commit(), .commit(single[0]))
    }

    func testQuickTapBehavior() {
        var session = SwitcherSession()
        let items = sampleItems(3)

        XCTAssertEqual(session.begin(items: items, quickTapEnabled: true, focusedContext: .known(items[0].id)), .armQuickTapTimer)
        XCTAssertEqual(session.phase, .pendingShow)
        XCTAssertEqual(session.commit(), .commit(items[1]))
        XCTAssertEqual(session.phase, .idle)

        XCTAssertEqual(session.begin(items: items, quickTapEnabled: true, focusedContext: .known(items[0].id)), .armQuickTapTimer)
        XCTAssertEqual(session.quickTapTimerFired(), .showPanel)
        XCTAssertEqual(session.phase, .visible)
        XCTAssertEqual(session.cancel(), .cancel)

        XCTAssertEqual(session.begin(items: items, quickTapEnabled: true, focusedContext: .known(items[0].id)), .armQuickTapTimer)
        XCTAssertEqual(session.step(.forward), .showPanel)
        XCTAssertEqual(session.phase, .visible)
        XCTAssertEqual(session.selectedIndex, 2)
    }

    func testUpdateItemsDuringActiveSession() {
        var session = SwitcherSession()
        let items = sampleItems(4)
        _ = session.begin(items: items, quickTapEnabled: false, focusedContext: .known(items[0].id))
        _ = session.step(.forward) // selected Win3 (index 2)

        let withoutFirst = Array(items.dropFirst())
        XCTAssertEqual(session.updateItems(withoutFirst), .selectionChanged)
        XCTAssertEqual(session.selectedItem?.id, WindowID(3))
        XCTAssertEqual(session.selectedIndex, 1)

        let onlyWin2 = [items[1]]
        XCTAssertEqual(session.updateItems(onlyWin2), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 0)
        XCTAssertEqual(session.selectedItem?.id, WindowID(2))

        XCTAssertEqual(session.updateItems([]), .cancel)
        XCTAssertEqual(session.phase, .idle)
    }

    func testVerticalGridNavigationAndMouseSelection() {
        var session = SwitcherSession()
        // 8 items laid out in 6 columns:
        // Row 0: 0 1 2 3 4 5
        // Row 1: 6 7
        let items = sampleItems(8)
        _ = session.begin(items: items, direction: .forward, quickTapEnabled: false, focusedContext: .known(items[0].id))
        XCTAssertEqual(session.selectedIndex, 1)

        // Down from col 1 row 0 -> index 7 (col 1 row 1)
        XCTAssertEqual(session.stepVertical(.down, columns: 6), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 7)

        // Down from row 1 -> wraps to row 0 col 1 (index 1)
        XCTAssertEqual(session.stepVertical(.down, columns: 6), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 1)

        // Select index 4 directly (mouse hover/click)
        XCTAssertEqual(session.select(index: 4), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 4)

        // Down from row 0 col 4 (short last row) -> clamps to last item (index 7)
        XCTAssertEqual(session.stepVertical(.down, columns: 6), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 7)

        // Up from row 1 col 1 -> row 0 col 1 (index 1)
        XCTAssertEqual(session.stepVertical(.up, columns: 6), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 1)

        // Select index 4, then Up from row 0 -> wraps to last row clamped (index 7)
        _ = session.select(index: 4)
        XCTAssertEqual(session.stepVertical(.up, columns: 6), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 7)

        // Select index 0, then Up -> wraps to row 1 col 0 (index 6)
        _ = session.select(index: 0)
        XCTAssertEqual(session.stepVertical(.up, columns: 6), .selectionChanged)
        XCTAssertEqual(session.selectedIndex, 6)

        // Single-row grid: vertical step is no-op
        _ = session.cancel()
        _ = session.begin(items: sampleItems(3), quickTapEnabled: false, focusedContext: .known(WindowID(1)))
        XCTAssertEqual(session.stepVertical(.down, columns: 6), .noop)
        XCTAssertEqual(session.stepVertical(.up, columns: 6), .noop)
    }
}

final class ShortcutSpecTests: XCTestCase {
    func testShortcutValidation() {
        XCTAssertTrue(ShortcutSpec.defaultShortcut.isValidForSwitcher)
        XCTAssertFalse(ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.command]).isValidForSwitcher)
        XCTAssertFalse(ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.command, .shift]).isValidForSwitcher)
        XCTAssertFalse(ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: []).isValidForSwitcher)
        XCTAssertFalse(ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.shift]).isValidForSwitcher)
        XCTAssertTrue(ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.control]).isValidForSwitcher)
        XCTAssertTrue(ShortcutSpec(keyCode: 50, modifiers: [.option]).isValidForSwitcher)
    }

    func testPreferencesCodableRoundTrip() throws {
        let original = AppPreferences(
            shortcut: ShortcutSpec(keyCode: 50, modifiers: [.control, .option]),
            includeMinimized: false,
            excludedBundleIDs: ["com.example.one", "com.example.two"],
            launchAtLogin: true
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: data)
        XCTAssertEqual(decoded, original)
    }
}

final class MonitorReliabilityTests: XCTestCase {
    func testHealthTrackerIgnoresTransientFailuresAndAutoRecovers() {
        var tracker = FullModeHealthTracker(hasRequiredSymbols: true, failureThreshold: 3)
        XCTAssertTrue(tracker.isFullModeActive)

        // Two transient failures (e.g. sleep/wake or display hotplug) must NOT degrade full mode.
        XCTAssertFalse(tracker.recordFailure(for: .managedSpaces))
        XCTAssertTrue(tracker.isFullModeActive)
        XCTAssertFalse(tracker.recordFailure(for: .managedSpaces))
        XCTAssertTrue(tracker.isFullModeActive)

        // A success on the same endpoint resets its failure streak.
        XCTAssertFalse(tracker.recordSuccess(for: .managedSpaces))
        XCTAssertEqual(tracker.consecutiveFailures(for: .managedSpaces), 0)
        XCTAssertTrue(tracker.isFullModeActive)

        // Three consecutive failures on one endpoint transition into degraded mode.
        XCTAssertFalse(tracker.recordFailure(for: .allSpaceWindowRows))
        XCTAssertFalse(tracker.recordFailure(for: .allSpaceWindowRows))
        XCTAssertTrue(tracker.recordFailure(for: .allSpaceWindowRows))
        XCTAssertFalse(tracker.isFullModeActive)
        XCTAssertTrue(tracker.isDegraded)

        // Further failures do not re-trigger the transition flag.
        XCTAssertFalse(tracker.recordFailure(for: .allSpaceWindowRows))
        XCTAssertFalse(tracker.isFullModeActive)

        // A subsequent successful call on the degraded endpoint recovers full mode.
        XCTAssertTrue(tracker.recordSuccess(for: .allSpaceWindowRows))
        XCTAssertTrue(tracker.isFullModeActive)
        XCTAssertFalse(tracker.isDegraded)
    }

    func testHealthyManagedSpacesCannotMaskBrokenWindowRowsEndpoint() {
        var tracker = FullModeHealthTracker(hasRequiredSymbols: true, failureThreshold: 5)
        XCTAssertTrue(tracker.isFullModeActive)

        // Simulate macOS upgrade breaking allSpaceWindowRows while managedSpaces keeps succeeding.
        for round in 1...4 {
            XCTAssertFalse(tracker.recordSuccess(for: .managedSpaces))
            XCTAssertFalse(tracker.recordFailure(for: .allSpaceWindowRows))
            XCTAssertEqual(tracker.consecutiveFailures(for: .allSpaceWindowRows), round)
            XCTAssertTrue(tracker.isFullModeActive)
        }

        // 5th consecutive failure of allSpaceWindowRows must degrade full mode even though managedSpaces succeeded.
        XCTAssertFalse(tracker.recordSuccess(for: .managedSpaces))
        XCTAssertTrue(tracker.recordFailure(for: .allSpaceWindowRows))
        XCTAssertFalse(tracker.isFullModeActive)
        XCTAssertTrue(tracker.isDegraded)

        // Subsequent managedSpaces successes must NOT falsely recover while allSpaceWindowRows is still failing.
        XCTAssertFalse(tracker.recordSuccess(for: .managedSpaces))
        XCTAssertFalse(tracker.isFullModeActive)
        XCTAssertTrue(tracker.isDegraded)

        // Recovery happens only once allSpaceWindowRows itself succeeds.
        XCTAssertTrue(tracker.recordSuccess(for: .allSpaceWindowRows))
        XCTAssertTrue(tracker.isFullModeActive)
        XCTAssertFalse(tracker.isDegraded)
    }

    func testHealthTrackerWithoutSymbolsStaysUnavailable() {
        var tracker = FullModeHealthTracker(hasRequiredSymbols: false, failureThreshold: 3)
        XCTAssertFalse(tracker.isFullModeActive)
        XCTAssertTrue(tracker.isDegraded)
        XCTAssertFalse(tracker.recordSuccess(for: .managedSpaces))
        XCTAssertFalse(tracker.recordSuccess(for: .allSpaceWindowRows))
        XCTAssertFalse(tracker.isFullModeActive)
    }

    func testProvisionalTrackerExpiresGhostSurfacesWithoutFlashingOnReprobe() {
        var tracker = ProvisionalWindowTracker(maxUnresolvedPasses: 4, cooldownSeconds: 30.0)
        let ghostID = WindowID(9001)
        let confirmedID = WindowID(9002)

        // First-seen unresolved window gets 4 clean probe passes as provisional, then enters cooldown.
        for i in 1...4 {
            XCTAssertEqual(
                tracker.decideForUnresolved(
                    windowID: ghostID,
                    hasConfirmedPriorRecord: false,
                    didCompleteCleanSweep: true,
                    now: Double(i)
                ),
                .emitProvisionalAndContinueProbe
            )
        }
        XCTAssertEqual(
            tracker.decideForUnresolved(
                windowID: ghostID,
                hasConfirmedPriorRecord: false,
                didCompleteCleanSweep: true,
                now: 5.0
            ),
            .dropAsUnresolvable
        )
        XCTAssertTrue(tracker.activeExhaustedIDs(at: 10.0).contains(ghostID))
        XCTAssertTrue(tracker.previouslyFailedIDs.contains(ghostID))

        // While inside cooldown window (5.0 ..< 35.0), reconcile skips the ghost surface.
        XCTAssertEqual(
            tracker.decideForUnresolved(
                windowID: ghostID,
                hasConfirmedPriorRecord: false,
                didCompleteCleanSweep: true,
                now: 20.0
            ),
            .dropAsUnresolvable
        )

        // Once cooldown expires (>= 35.0), re-probing runs SILENTLY without flashing the ghost entry!
        XCTAssertFalse(tracker.activeExhaustedIDs(at: 35.0).contains(ghostID))
        XCTAssertEqual(
            tracker.decideForUnresolved(
                windowID: ghostID,
                hasConfirmedPriorRecord: false,
                didCompleteCleanSweep: true,
                now: 35.0
            ),
            .suppressDisplayAndContinueProbe
        )
        // After 1 silent re-probe pass fails, it returns directly to cooldown.
        XCTAssertEqual(
            tracker.decideForUnresolved(
                windowID: ghostID,
                hasConfirmedPriorRecord: false,
                didCompleteCleanSweep: true,
                now: 36.0
            ),
            .dropAsUnresolvable
        )
        XCTAssertTrue(tracker.activeExhaustedIDs(at: 40.0).contains(ghostID))

        // Clearing cooldowns on Space switch also re-probes SILENTLY (never flashes ghost entry!).
        tracker.clearExhaustedCooldowns()
        XCTAssertFalse(tracker.activeExhaustedIDs(at: 40.0).contains(ghostID))
        XCTAssertTrue(tracker.previouslyFailedIDs.contains(ghostID))
        XCTAssertEqual(
            tracker.decideForUnresolved(
                windowID: ghostID,
                hasConfirmedPriorRecord: false,
                didCompleteCleanSweep: true,
                now: 40.0
            ),
            .suppressDisplayAndContinueProbe
        )

        // A previously AX-confirmed window is retained across transient unresolved passes.
        for i in 1...6 {
            XCTAssertEqual(
                tracker.decideForUnresolved(
                    windowID: confirmedID,
                    hasConfirmedPriorRecord: true,
                    didCompleteCleanSweep: true,
                    now: Double(50 + i)
                ),
                .retainConfirmedRecord
            )
        }

        // If AX later confirms ghostID, it clears previouslyFailedIDs cleanly.
        tracker.markResolved(ghostID)
        XCTAssertFalse(tracker.previouslyFailedIDs.contains(ghostID))
        XCTAssertFalse(tracker.activeExhaustedIDs(at: 60.0).contains(ghostID))

        // Pruning vanished windows cleans up closed IDs (including previouslyFailedIDs).
        let closedGhost = WindowID(9003)
        for i in 1...5 {
            _ = tracker.decideForUnresolved(
                windowID: closedGhost,
                hasConfirmedPriorRecord: false,
                didCompleteCleanSweep: true,
                now: Double(70 + i)
            )
        }
        XCTAssertTrue(tracker.previouslyFailedIDs.contains(closedGhost))
        tracker.pruneVanished(keeping: [confirmedID])
        XCTAssertFalse(tracker.activeExhaustedIDs(at: 80.0).contains(closedGhost))
        XCTAssertFalse(tracker.previouslyFailedIDs.contains(closedGhost))
    }

    func testUnresponsiveOrTimeTruncatedProbePassesNeverBlacklistWindow() {
        var tracker = ProvisionalWindowTracker(maxUnresolvedPasses: 4, cooldownSeconds: 30.0)
        let bootingWindowID = WindowID(9100)

        // Simulate a frozen / slow-booting / time-truncated app across 10 consecutive passes.
        for i in 1...10 {
            let decision = tracker.decideForUnresolved(
                windowID: bootingWindowID,
                hasConfirmedPriorRecord: false,
                didCompleteCleanSweep: false,
                now: Double(i)
            )
            XCTAssertEqual(decision, .emitProvisionalAndContinueProbe)
            XCTAssertEqual(tracker.provisionalPassCounts[bootingWindowID] ?? 0, 0)
            XCTAssertFalse(tracker.activeExhaustedIDs(at: Double(i)).contains(bootingWindowID))
            XCTAssertFalse(tracker.previouslyFailedIDs.contains(bootingWindowID))
        }

        // Once the app recovers and AX resolves the window, markResolved clears everything cleanly.
        tracker.markResolved(bootingWindowID)
        XCTAssertTrue(tracker.activeExhaustedIDs(at: 11.0).isEmpty)
    }

    func testReconcileCoalescerDropsDuplicateRequestsAndRunsAtMostOneFollowUp() {
        var coalescer = ReconcileCoalescer()
        XCTAssertEqual(coalescer.state, .idle)

        // First request starts immediately.
        XCTAssertTrue(coalescer.requestStart())
        XCTAssertEqual(coalescer.state, .running)

        // Burst of overlapping requests while running are coalesced into one pending follow-up.
        XCTAssertFalse(coalescer.requestStart())
        XCTAssertFalse(coalescer.requestStart())
        XCTAssertFalse(coalescer.requestStart())
        XCTAssertEqual(coalescer.state, .runningWithPendingFollowUp)

        // First pass completes -> triggers exactly one follow-up pass.
        XCTAssertTrue(coalescer.completePass())
        XCTAssertEqual(coalescer.state, .running)

        // Follow-up pass completes with no new requests -> returns to idle.
        XCTAssertFalse(coalescer.completePass())
        XCTAssertEqual(coalescer.state, .idle)

        // Next request starts fresh.
        XCTAssertTrue(coalescer.requestStart())
        XCTAssertFalse(coalescer.completePass())
        XCTAssertEqual(coalescer.state, .idle)
    }

    func testRetainingPreviouslyTrackedRecordPreservesMRUAndTitle() {
        var store = WindowListStore()
        let w1 = makeWindow(id: 1, pid: 10, title: "Active Window")
        let w2 = makeWindow(id: 2, pid: 20, title: "Other Space Doc", isOnCurrentSpace: false, spaceLocation: .otherDesktop(2))
        let w3 = makeWindow(id: 3, pid: 30, title: "Third Window")
        store.seedInitialWindows([w1, w2, w3], zOrderedIDs: [WindowID(1), WindowID(2), WindowID(3)])
        store.promoteToFront(WindowID(2), isOwnerAppActive: true) // MRU: 2, 1, 3

        // Simulate a reconcile pass where w2's AX handle wasn't re-probed in time,
        // so the retained existing metadata (with updated space) is kept instead of dropped.
        var retainedW2 = store.record(for: WindowID(2))!
        retainedW2.spaceLocation = .otherDesktop(3)
        store.reconcileAllWindows([w1, retainedW2, w3])

        let ordered = store.orderedWindows()
        XCTAssertEqual(ordered.map(\.id), [WindowID(2), WindowID(1), WindowID(3)])
        XCTAssertEqual(ordered[0].title, "Other Space Doc")
        XCTAssertEqual(ordered[0].spaceBadgeText, "桌面 3")
    }
}

final class WindowCandidateFilterTests: XCTestCase {
    private func makeCandidate(
        windowID: UInt32 = 100,
        pid: Int32 = 10,
        level: Int32 = 0,
        parentWindowID: UInt32 = 0,
        isDocumentSurface: Bool = true,
        isOrderedIn: Bool = true,
        isMinimizedTag: Bool = false,
        isHiddenAppTag: Bool = false,
        hasManagedDocumentTag: Bool = true,
        appIsHidden: Bool = false,
        bounds: WindowRect? = WindowRect(x: 0, y: 0, width: 800, height: 600)
    ) -> WindowCandidateInput {
        WindowCandidateInput(
            windowID: windowID,
            pid: pid,
            level: level,
            parentWindowID: parentWindowID,
            isDocumentSurface: isDocumentSurface,
            isOrderedIn: isOrderedIn,
            isMinimizedTag: isMinimizedTag,
            isHiddenAppTag: isHiddenAppTag,
            hasManagedDocumentTag: hasManagedDocumentTag,
            appIsHidden: appIsHidden,
            bounds: bounds
        )
    }

    func testAcceptsStandardMinimizedAndHiddenCandidates() {
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(makeCandidate(), minimumWindowSize: 60))

        // Minimized window is accepted even if unordered and bounds are tiny or nil.
        let minimized = makeCandidate(
            isOrderedIn: false,
            isMinimizedTag: true,
            bounds: WindowRect(x: 0, y: 0, width: 10, height: 10)
        )
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(minimized, minimumWindowSize: 60))

        // Hidden-app window is accepted even if unordered and bounds are tiny.
        let hidden = makeCandidate(
            isOrderedIn: false,
            isHiddenAppTag: true,
            appIsHidden: true,
            bounds: .zero
        )
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(hidden, minimumWindowSize: 60))
    }

    func testRejectsNonStandardParentedTinyOrDeadSurfaces() {
        // Non-zero level (floating panel / menu bar / tooltip).
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(makeCandidate(level: 3), minimumWindowSize: 60))
        // Child window with parentWindowID != 0.
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(makeCandidate(parentWindowID: 42), minimumWindowSize: 60))
        // Not a document surface.
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(makeCandidate(isDocumentSurface: false), minimumWindowSize: 60))
        // Neither ordered-in, minimized, hidden, nor managed document.
        XCTAssertFalse(
            WindowCandidateFilter.shouldInclude(
                makeCandidate(
                    isOrderedIn: false,
                    isMinimizedTag: false,
                    isHiddenAppTag: false,
                    hasManagedDocumentTag: false,
                    appIsHidden: false
                ),
                minimumWindowSize: 60
            )
        )
        // Tiny visible surface rejected by minimumWindowSize.
        XCTAssertFalse(
            WindowCandidateFilter.shouldInclude(
                makeCandidate(bounds: WindowRect(x: 0, y: 0, width: 40, height: 80)),
                minimumWindowSize: 60
            )
        )
        XCTAssertFalse(
            WindowCandidateFilter.shouldInclude(
                makeCandidate(bounds: WindowRect(x: 0, y: 0, width: 120, height: 30)),
                minimumWindowSize: 60
            )
        )
    }
}

final class AppResultMergerTests: XCTestCase {
    func testRetainsConfirmedPriorRecordAndUpdatesLiveState() {
        var tracker = ProvisionalWindowTracker(maxUnresolvedPasses: 4, cooldownSeconds: 30.0)
        let confirmed = makeWindow(
            id: 500,
            pid: 42,
            title: "Project Spec",
            isMinimized: true,
            isOnCurrentSpace: false,
            spaceLocation: .otherDesktop(2)
        )
        let unresolved = UnresolvedWindowCandidate(
            windowID: WindowID(500),
            windowNumber: 500,
            spaceLocation: .otherDesktop(3),
            isFullscreen: false,
            isMinimized: false, // deminiaturized on another space
            isAppHidden: false,
            frame: WindowRect(x: 20, y: 40, width: 900, height: 700),
            hasWSRow: true
        )

        let output = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 42,
                bundleIdentifier: "com.example.editor",
                appName: "Editor",
                appIsHidden: false,
                resolvedWindows: [],
                unresolvedCandidates: [unresolved],
                priorRecords: [WindowID(500): confirmed],
                didCompleteCleanSweep: true,
                now: 10.0
            ),
            tracker: &tracker
        )

        XCTAssertEqual(output.finalWindows.count, 1)
        XCTAssertEqual(output.finalWindows[0].title, "Project Spec")
        XCTAssertEqual(output.finalWindows[0].spaceLocation, .otherDesktop(3))
        XCTAssertFalse(output.finalWindows[0].isMinimized)
        XCTAssertFalse(output.finalWindows[0].isProvisional)
        XCTAssertEqual(output.probeWindowIDs, [WindowID(500)])
    }

    func testProvisionalLifecycleSuppressesPreviouslyFailedAndDropsDuringCooldown() {
        var tracker = ProvisionalWindowTracker(maxUnresolvedPasses: 2, cooldownSeconds: 30.0)
        let candidate = UnresolvedWindowCandidate(
            windowID: WindowID(777),
            windowNumber: 777,
            spaceLocation: .otherDesktop(2),
            isFullscreen: false,
            isMinimized: false,
            isAppHidden: false,
            frame: WindowRect(x: 0, y: 0, width: 600, height: 400),
            hasWSRow: true
        )

        // Passes 1..2: first-seen provisional is displayed and scheduled for probing.
        for t in [1.0, 2.0] {
            let out = AppResultMerger.merge(
                AppResultMergeInput(
                    pid: 55,
                    bundleIdentifier: "com.example.app",
                    appName: "Demo",
                    appIsHidden: false,
                    resolvedWindows: [],
                    unresolvedCandidates: [candidate],
                    priorRecords: [:],
                    didCompleteCleanSweep: true,
                    now: t
                ),
                tracker: &tracker
            )
            XCTAssertEqual(out.finalWindows.count, 1)
            XCTAssertTrue(out.finalWindows[0].isProvisional)
            XCTAssertEqual(out.probeWindowIDs, [WindowID(777)])
        }

        // Pass 3: exhausted -> dropped from both finalWindows and probeWindowIDs (enters cooldown).
        let dropped = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 55,
                bundleIdentifier: "com.example.app",
                appName: "Demo",
                appIsHidden: false,
                resolvedWindows: [],
                unresolvedCandidates: [candidate],
                priorRecords: [:],
                didCompleteCleanSweep: true,
                now: 3.0
            ),
            tracker: &tracker
        )
        XCTAssertTrue(dropped.finalWindows.isEmpty)
        XCTAssertTrue(dropped.probeWindowIDs.isEmpty)

        // After cooldown expires (>= 33.0): silent background re-probe (NOT emitted in finalWindows,
        // but returned in probeWindowIDs).
        let silentReprobe = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 55,
                bundleIdentifier: "com.example.app",
                appName: "Demo",
                appIsHidden: false,
                resolvedWindows: [],
                unresolvedCandidates: [candidate],
                priorRecords: [:],
                didCompleteCleanSweep: true,
                now: 35.0
            ),
            tracker: &tracker
        )
        XCTAssertTrue(silentReprobe.finalWindows.isEmpty)
        XCTAssertEqual(silentReprobe.probeWindowIDs, [WindowID(777)])

        // Once resolved by AX, appears normally and clears previouslyFailedIDs.
        let resolvedMeta = makeWindow(id: 777, pid: 55, title: "Real Title")
        let resolvedOut = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 55,
                bundleIdentifier: "com.example.app",
                appName: "Demo",
                appIsHidden: false,
                resolvedWindows: [resolvedMeta],
                unresolvedCandidates: [],
                priorRecords: [:],
                didCompleteCleanSweep: true,
                now: 36.0
            ),
            tracker: &tracker
        )
        XCTAssertEqual(resolvedOut.finalWindows.map(\.title), ["Real Title"])
        XCTAssertTrue(resolvedOut.probeWindowIDs.isEmpty)
        XCTAssertFalse(tracker.previouslyFailedIDs.contains(WindowID(777)))
    }
}
