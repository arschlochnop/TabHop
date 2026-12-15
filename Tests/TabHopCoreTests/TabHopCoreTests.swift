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

    func testReconcileAllWindowsToleratesDuplicateWindowIDsWithoutCrashing() {
        var store = WindowListStore()
        let first = makeWindow(id: 1, pid: 10, title: "Old Title")
        let duplicate = makeWindow(id: 1, pid: 10, title: "Latest Title")
        let other = makeWindow(id: 2, pid: 20, title: "Second")
        store.reconcileAllWindows([first, duplicate, other])

        let ordered = store.orderedWindows()
        XCTAssertEqual(ordered.map(\.id), [WindowID(1), WindowID(2)])
        XCTAssertEqual(ordered[0].title, "Latest Title")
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

    func testUpdateItemsDuringSessionPreservesStableOrderUpdatesInPlaceAndAppendsNew() {
        var session = SwitcherSession()
        let initial = sampleItems(3) // Win1, Win2, Win3
        _ = session.begin(items: initial, quickTapEnabled: false, focusedContext: .known(WindowID(1)))
        XCTAssertEqual(session.selectedItem?.id, WindowID(2))

        // Incoming update reverses MRU order, updates Win2's title & badge, removes Win1, adds Win4.
        let win3 = initial[2]
        let updatedWin2 = WindowItem(
            metadata: WindowMetadata(
                id: WindowID(2),
                pid: 102,
                bundleIdentifier: "com.example.app2",
                appName: "App2",
                title: "Win2 Renamed",
                role: "AXWindow",
                subrole: "AXStandardWindow",
                isMinimized: false,
                frame: WindowRect(x: 0, y: 0, width: 800, height: 600),
                isOnCurrentSpace: false,
                spaceLocation: .otherDesktop(2)
            )
        )
        let newWin4 = WindowItem(
            metadata: WindowMetadata(
                id: WindowID(4),
                pid: 104,
                bundleIdentifier: "com.example.app4",
                appName: "App4",
                title: "Win4",
                role: "AXWindow",
                subrole: "AXStandardWindow",
                isMinimized: false,
                frame: WindowRect(x: 0, y: 0, width: 800, height: 600),
                isOnCurrentSpace: true
            )
        )

        let res = session.updateItems([win3, newWin4, updatedWin2])
        XCTAssertEqual(res, .selectionChanged)
        // Existing survivors keep their original relative order (Win2 before Win3),
        // Win1 is removed, and Win4 is appended to the end.
        XCTAssertEqual(session.items.map(\.id), [WindowID(2), WindowID(3), WindowID(4)])
        XCTAssertEqual(session.items[0].title, "Win2 Renamed")
        XCTAssertEqual(session.items[0].spaceBadgeText, "桌面 2")
        XCTAssertEqual(session.selectedItem?.id, WindowID(2))
        XCTAssertEqual(session.selectedIndex, 0)

        // Identical update is a no-op.
        XCTAssertEqual(session.updateItems([win3, newWin4, updatedWin2]), .noop)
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
        XCTAssertFalse(ShortcutSpec.defaultShortcut.requiresEventTap)

        let cmdTab = ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.command])
        let cmdShiftTab = ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.command, .shift])
        XCTAssertTrue(cmdTab.isValidForSwitcher)
        XCTAssertTrue(cmdTab.requiresEventTap)
        XCTAssertTrue(cmdShiftTab.isValidForSwitcher)
        XCTAssertTrue(cmdShiftTab.requiresEventTap)

        XCTAssertFalse(ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: []).isValidForSwitcher)
        XCTAssertFalse(ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.shift]).isValidForSwitcher)

        let ctrlTab = ShortcutSpec(keyCode: ShortcutSpec.tabKeyCode, modifiers: [.control])
        let optBacktick = ShortcutSpec(keyCode: 50, modifiers: [.option])
        let cmdBacktick = ShortcutSpec(keyCode: 50, modifiers: [.command])
        XCTAssertTrue(ctrlTab.isValidForSwitcher)
        XCTAssertFalse(ctrlTab.requiresEventTap)
        XCTAssertTrue(optBacktick.isValidForSwitcher)
        XCTAssertFalse(optBacktick.requiresEventTap)
        XCTAssertTrue(cmdBacktick.isValidForSwitcher)
        XCTAssertFalse(cmdBacktick.requiresEventTap)
    }

    func testEventTapMatcherConsumesCommandTabAndSessionKeysWithoutAffectingOtherKeys() {
        let cmdTab = ShortcutSpec.commandTabShortcut

        // Primary forward & backward triggers work both when idle and during active session.
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: ShortcutSpec.tabKeyCode,
                modifiers: [.command],
                isAutoRepeat: false,
                shortcut: cmdTab,
                isSessionActive: false
            ),
            .consume(action: .primaryForward, isAutoRepeat: false)
        )
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: ShortcutSpec.tabKeyCode,
                modifiers: [.command, .shift],
                isAutoRepeat: true,
                shortcut: cmdTab,
                isSessionActive: true
            ),
            .consume(action: .primaryBackward, isAutoRepeat: true)
        )

        // Unrelated shortcuts & normal keys ALWAYS pass through.
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: 8, // C
                modifiers: [.command],
                isAutoRepeat: false,
                shortcut: cmdTab,
                isSessionActive: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: ShortcutSpec.tabKeyCode,
                modifiers: [.option],
                isAutoRepeat: false,
                shortcut: cmdTab,
                isSessionActive: false
            ),
            .passThrough
        )

        // Arrows and Escape pass through when idle, and consume ONLY during an active session.
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: EventTapHotkeyMatcher.rightArrowKeyCode,
                modifiers: [.command],
                isAutoRepeat: false,
                shortcut: cmdTab,
                isSessionActive: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: EventTapHotkeyMatcher.rightArrowKeyCode,
                modifiers: [.command],
                isAutoRepeat: false,
                shortcut: cmdTab,
                isSessionActive: true
            ),
            .consume(action: .moveForward, isAutoRepeat: false)
        )
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: EventTapHotkeyMatcher.escapeKeyCode,
                modifiers: [],
                isAutoRepeat: false,
                shortcut: cmdTab,
                isSessionActive: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            EventTapHotkeyMatcher.matchKeyDown(
                keyCode: EventTapHotkeyMatcher.escapeKeyCode,
                modifiers: [.command],
                isAutoRepeat: false,
                shortcut: cmdTab,
                isSessionActive: true
            ),
            .consume(action: .cancel, isAutoRepeat: false)
        )

        // KeyUp consumption & primary modifier hold checks.
        XCTAssertFalse(EventTapHotkeyMatcher.shouldConsumeKeyUp(keyCode: ShortcutSpec.tabKeyCode, shortcut: cmdTab, isSessionActive: false))
        XCTAssertTrue(EventTapHotkeyMatcher.shouldConsumeKeyUp(keyCode: ShortcutSpec.tabKeyCode, shortcut: cmdTab, isSessionActive: true))
        XCTAssertTrue(EventTapHotkeyMatcher.arePrimaryModifiersHeld(modifiers: [.command, .shift], shortcut: cmdTab))
        XCTAssertFalse(EventTapHotkeyMatcher.arePrimaryModifiersHeld(modifiers: [.shift], shortcut: cmdTab))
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

    func testProbeCoverageResetsOnNewWindowContinuesAfterTimeoutAndIgnoresUnresponsive() {
        var tracker = ProbeCoverageTracker(coverageLimit: 16_384, cooldownDurations: [30, 120, 600])
        let pid: Int32 = 42
        let winA = WindowID(1001)
        let winB = WindowID(1002)

        // Register winA and advance partway (time-budget truncation).
        XCTAssertEqual(tracker.registerPending(pid: pid, windowIDs: [winA], now: 1.0), [winA])
        XCTAssertEqual(tracker.startCursor(forPID: pid), 0)

        let cooled1 = tracker.recordProbeStep(
            pid: pid,
            resolvedIDs: [],
            stillUnresolvedIDs: [winA],
            nextCursor: 4_000,
            outcome: .timeBudgetReached,
            now: 1.2
        )
        XCTAssertTrue(cooled1.isEmpty)
        XCTAssertEqual(tracker.startCursor(forPID: pid), 4_000)
        XCTAssertEqual(tracker.appStates[pid]?.coveredUpperBound, 4_000)

        // Unresponsive / apiDisabled stop must NOT advance cursor or coverage and must NOT enter cooldown.
        let cooled2 = tracker.recordProbeStep(
            pid: pid,
            resolvedIDs: [],
            stillUnresolvedIDs: [winA],
            nextCursor: 9_999,
            outcome: .appUnresponsive,
            now: 2.0
        )
        XCTAssertTrue(cooled2.isEmpty)
        XCTAssertEqual(tracker.startCursor(forPID: pid), 4_000)
        XCTAssertEqual(tracker.appStates[pid]?.coveredUpperBound, 4_000)
        XCTAssertFalse(tracker.isInCooldown(winA, at: 2.0))

        let cooled3 = tracker.recordProbeStep(
            pid: pid,
            resolvedIDs: [],
            stillUnresolvedIDs: [winA],
            nextCursor: 16_384,
            outcome: .apiDisabled,
            now: 3.0
        )
        XCTAssertTrue(cooled3.isEmpty)
        XCTAssertEqual(tracker.startCursor(forPID: pid), 4_000)

        // When a brand-new window winB joins pending set, cursor & coverage reset to 0.
        XCTAssertEqual(tracker.registerPending(pid: pid, windowIDs: [winA, winB], now: 4.0), [winA, winB])
        XCTAssertEqual(tracker.startCursor(forPID: pid), 0)
        XCTAssertEqual(tracker.appStates[pid]?.coveredUpperBound, 0)

        // Continuing across multiple truncated/completed spans until reaching coverageLimit (16_384).
        _ = tracker.recordProbeStep(pid: pid, resolvedIDs: [], stillUnresolvedIDs: [winA, winB], nextCursor: 6_000, outcome: .timeBudgetReached, now: 5.0)
        _ = tracker.recordProbeStep(pid: pid, resolvedIDs: [winA], stillUnresolvedIDs: [winB], nextCursor: 12_000, outcome: .spanCompleted, now: 6.0)
        XCTAssertFalse(tracker.isInCooldown(winA, at: 6.0))
        XCTAssertFalse(tracker.isInCooldown(winB, at: 6.0))

        // Reaching coverageLimit puts only remaining winB into level-0 cooldown (30s).
        let cooledFinal = tracker.recordProbeStep(
            pid: pid,
            resolvedIDs: [],
            stillUnresolvedIDs: [winB],
            nextCursor: 16_384,
            outcome: .spanCompleted,
            now: 10.0
        )
        XCTAssertEqual(cooledFinal, [winB])
        XCTAssertEqual(tracker.cooldowns[winB], ProbeCooldownState(level: 0, until: 40.0))
        XCTAssertTrue(tracker.previouslyFailedIDs.contains(winB))
        XCTAssertNil(tracker.appStates[pid])
    }

    func testProbeCooldownEscalationRelaxationAndRecovery() {
        var tracker = ProbeCoverageTracker(coverageLimit: 1_024, cooldownDurations: [30, 120, 600])
        let pid: Int32 = 88
        let ghost = WindowID(8801)

        // Cycle 1 -> level 0 (30s): until = 10 + 30 = 40
        _ = tracker.registerPending(pid: pid, windowIDs: [ghost], now: 10.0)
        _ = tracker.recordProbeStep(pid: pid, resolvedIDs: [], stillUnresolvedIDs: [ghost], nextCursor: 1_024, outcome: .spanCompleted, now: 10.0)
        XCTAssertEqual(tracker.cooldowns[ghost], ProbeCooldownState(level: 0, until: 40.0))

        // Space switch at level 0 keeps level 0 and does NOT clear remaining timer.
        tracker.relaxCooldowns(at: 20.0)
        XCTAssertEqual(tracker.cooldowns[ghost], ProbeCooldownState(level: 0, until: 40.0))
        XCTAssertTrue(tracker.isInCooldown(ghost, at: 20.0))

        // After level-0 cooldown expires (t=45): display is suppressed (no ghost flash), silent reprobe runs.
        XCTAssertEqual(
            tracker.decideDisplayForUnresolved(windowID: ghost, hasConfirmedPriorRecord: false, isMinimized: false, now: 45.0),
            .suppressDisplayAndContinueProbe
        )
        // Cycle 2 fails -> escalates to level 1 (120s): until = 45 + 120 = 165
        _ = tracker.registerPending(pid: pid, windowIDs: [ghost], now: 45.0)
        _ = tracker.recordProbeStep(pid: pid, resolvedIDs: [], stillUnresolvedIDs: [ghost], nextCursor: 1_024, outcome: .spanCompleted, now: 45.0)
        XCTAssertEqual(tracker.cooldowns[ghost], ProbeCooldownState(level: 1, until: 165.0))

        // Cycle 3 fails at t=170 -> escalates to level 2 (600s cap): until = 170 + 600 = 770
        _ = tracker.registerPending(pid: pid, windowIDs: [ghost], now: 170.0)
        _ = tracker.recordProbeStep(pid: pid, resolvedIDs: [], stillUnresolvedIDs: [ghost], nextCursor: 1_024, outcome: .spanCompleted, now: 170.0)
        XCTAssertEqual(tracker.cooldowns[ghost], ProbeCooldownState(level: 2, until: 770.0))

        // Cycle 4 fails at t=800 -> stays capped at level 2 (600s): until = 1400
        _ = tracker.registerPending(pid: pid, windowIDs: [ghost], now: 800.0)
        _ = tracker.recordProbeStep(pid: pid, resolvedIDs: [], stillUnresolvedIDs: [ghost], nextCursor: 1_024, outcome: .spanCompleted, now: 800.0)
        XCTAssertEqual(tracker.cooldowns[ghost], ProbeCooldownState(level: 2, until: 1400.0))

        // Space switch at t=850 lowers level 2 -> 1 and caps remaining time to 850 + 120 = 970.
        tracker.relaxCooldowns(at: 850.0)
        XCTAssertEqual(tracker.cooldowns[ghost], ProbeCooldownState(level: 1, until: 970.0))

        // Second Space switch at t=860 lowers level 1 -> 0 and caps remaining time to 860 + 30 = 890.
        tracker.relaxCooldowns(at: 860.0)
        XCTAssertEqual(tracker.cooldowns[ghost], ProbeCooldownState(level: 0, until: 890.0))

        // Once AX resolves ghost, cooldown & failure history are cleared completely.
        tracker.markResolved(ghost)
        XCTAssertNil(tracker.cooldowns[ghost])
        XCTAssertFalse(tracker.previouslyFailedIDs.contains(ghost))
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

    func testRealMacOS2671SampledWindowServerRows() {
        func fromSample(
            wid: UInt32,
            tags: UInt64,
            attr: UInt64,
            appIsHidden: Bool = false,
            w: Double,
            h: Double
        ) -> WindowCandidateInput {
            WindowCandidateInput(
                windowID: wid,
                pid: 100,
                level: 0,
                parentWindowID: 0,
                isDocumentSurface: (tags & 0x1) != 0,
                isOrderedIn: (attr & 0x2) != 0,
                isMinimizedTag: (tags & (1 << 60)) != 0,
                isHiddenAppTag: (tags & (1 << 39)) != 0,
                hasManagedDocumentTag: (tags & 0x300000000000000) != 0,
                appIsHidden: appIsHidden,
                bounds: WindowRect(x: 0, y: 0, width: w, height: h)
            )
        }

        // 1. Normal window on current desktop (Lark wid=631)
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(fromSample(wid: 631, tags: 0x0300000100082401, attr: 0x3, w: 1728, h: 1039), minimumWindowSize: 60))
        // 2. Other desktop window (Chrome wid=92)
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(fromSample(wid: 92, tags: 0x0300000100082401, attr: 0x3, w: 1920, h: 1049), minimumWindowSize: 60))
        // 3. Native fullscreen window (Antigravity wid=4487) & fullscreen titlebar overlay (wid=4489)
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(fromSample(wid: 4487, tags: 0x0300040100082401, attr: 0x3, w: 1728, h: 1084), minimumWindowSize: 60))
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(fromSample(wid: 4489, tags: 0x08040401400c2080, attr: 0x3, w: 1728, h: 32), minimumWindowSize: 60))
        // 4. Minimized window (TextEdit wid=21577, identical tags on current & other desktop)
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(fromSample(wid: 21577, tags: 0x1300000100480001, attr: 0x1, w: 603, h: 505), minimumWindowSize: 60))
        // 5. Cmd+H hidden app (Calculator wid=21579)
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(fromSample(wid: 21579, tags: 0x0000008100480001, attr: 0x1, appIsHidden: true, w: 230, h: 408), minimumWindowSize: 60))
        // 6. Finder & Terminal active tab windows (wid=21606, wid=21611)
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(fromSample(wid: 21606, tags: 0x0300000100482001, attr: 0x3, w: 1712, h: 1055), minimumWindowSize: 60))
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(fromSample(wid: 21611, tags: 0x0300000100482001, attr: 0x3, w: 597, h: 421), minimumWindowSize: 60))
        // 7. Music Cmd+W ordered-out background surface (wid=21589): must be REJECTED upfront (zero ghost probing)!
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(fromSample(wid: 21589, tags: 0x0300000100480001, attr: 0x1, w: 980, h: 600), minimumWindowSize: 60))
        // 8. Inactive/closed dialog surfaces (Terminal wid=15969, Tailscale wid=213)
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(fromSample(wid: 15969, tags: 0x0000000100480001, attr: 0x0, w: 260, h: 234), minimumWindowSize: 60))
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(fromSample(wid: 213, tags: 0x0000000100480001, attr: 0x1, w: 600, h: 608), minimumWindowSize: 60))
    }
}

final class AppResultMergerTests: XCTestCase {
    func testRetainsConfirmedPriorRecordAndUpdatesLiveState() {
        var tracker = ProbeCoverageTracker(coverageLimit: 1_024, cooldownDurations: [30, 120, 600])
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
        var tracker = ProbeCoverageTracker(coverageLimit: 1_024, cooldownDurations: [30, 120, 600])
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

        // First-seen provisional is displayed and scheduled for probing.
        let first = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 55,
                bundleIdentifier: "com.example.app",
                appName: "Demo",
                appIsHidden: false,
                resolvedWindows: [],
                unresolvedCandidates: [candidate],
                priorRecords: [:],
                now: 1.0
            ),
            tracker: &tracker
        )
        XCTAssertEqual(first.finalWindows.count, 1)
        XCTAssertTrue(first.finalWindows[0].isProvisional)
        XCTAssertEqual(first.probeWindowIDs, [WindowID(777)])

        // Coverage completes without resolving -> enters cooldown.
        _ = tracker.registerPending(pid: 55, windowIDs: [WindowID(777)], now: 1.0)
        _ = tracker.recordProbeStep(
            pid: 55,
            resolvedIDs: [],
            stillUnresolvedIDs: [WindowID(777)],
            nextCursor: 1_024,
            outcome: .spanCompleted,
            now: 3.0
        )

        // During cooldown -> dropped from both finalWindows and probeWindowIDs.
        let dropped = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 55,
                bundleIdentifier: "com.example.app",
                appName: "Demo",
                appIsHidden: false,
                resolvedWindows: [],
                unresolvedCandidates: [candidate],
                priorRecords: [:],
                now: 10.0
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
                now: 36.0
            ),
            tracker: &tracker
        )
        XCTAssertEqual(resolvedOut.finalWindows.map(\.title), ["Real Title"])
        XCTAssertTrue(resolvedOut.probeWindowIDs.isEmpty)
        XCTAssertFalse(tracker.previouslyFailedIDs.contains(WindowID(777)))
    }

    func testMinimizedWithoutAXHandleNeverEmitsProvisionalAndExcludedAppsSkipProbing() {
        var tracker = ProbeCoverageTracker(coverageLimit: 1_024, cooldownDurations: [30, 120, 600])
        let minCandidate = UnresolvedWindowCandidate(
            windowID: WindowID(888),
            windowNumber: 888,
            spaceLocation: .otherDesktop(2),
            isFullscreen: false,
            isMinimized: true,
            isAppHidden: false,
            frame: WindowRect(x: 0, y: 0, width: 600, height: 400),
            hasWSRow: true
        )

        // Item 6a: Minimized window without AX handle must NOT emit a provisional item (still probed).
        let minOut = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 66,
                bundleIdentifier: "com.example.min",
                appName: "MinApp",
                appIsHidden: false,
                isAppExcluded: false,
                resolvedWindows: [],
                unresolvedCandidates: [minCandidate],
                priorRecords: [:],
                now: 1.0
            ),
            tracker: &tracker
        )
        XCTAssertTrue(minOut.finalWindows.isEmpty)
        XCTAssertEqual(minOut.probeWindowIDs, [WindowID(888)])

        // Item 6b: Excluded app must NOT emit provisional items and must NOT be probed.
        let excludedOut = AppResultMerger.merge(
            AppResultMergeInput(
                pid: 77,
                bundleIdentifier: "com.example.excluded",
                appName: "ExcludedApp",
                appIsHidden: false,
                isAppExcluded: true,
                resolvedWindows: [],
                unresolvedCandidates: [
                    UnresolvedWindowCandidate(
                        windowID: WindowID(999),
                        windowNumber: 999,
                        spaceLocation: .otherDesktop(2),
                        isFullscreen: false,
                        isMinimized: false,
                        isAppHidden: false,
                        frame: WindowRect(x: 0, y: 0, width: 600, height: 400),
                        hasWSRow: true
                    )
                ],
                priorRecords: [:],
                now: 1.0
            ),
            tracker: &tracker
        )
        XCTAssertTrue(excludedOut.finalWindows.isEmpty)
        XCTAssertTrue(excludedOut.probeWindowIDs.isEmpty)
    }
}

final class HotkeyRepeatStateTests: XCTestCase {
    func testHoldToRepeatDelaysThenRepeatsAndCancelsCleanlyOnReleaseOrSessionEnd() {
        var state = HotkeyRepeatState(initialDelay: 0.4, repeatInterval: 0.1)

        // Pressing when session is inactive arms nothing.
        XCTAssertEqual(
            state.keyPressed(id: 1, isRepeatable: true, isSessionActive: false),
            .none
        )
        XCTAssertNil(state.activeKeyID)

        // Pressing repeatable key during active session schedules initial 0.4s delay.
        XCTAssertEqual(
            state.keyPressed(id: 1, isRepeatable: true, isSessionActive: true),
            .scheduleInitial(delay: 0.4)
        )
        XCTAssertEqual(state.activeKeyID, 1)
        XCTAssertFalse(state.isRepeating)

        // First timer fire emits key 1 and switches to 0.1s repeat interval.
        let firstFire = state.timerFired(isSessionActive: true)
        XCTAssertEqual(firstFire.repeatKeyID, 1)
        XCTAssertEqual(firstFire.nextSchedule, .scheduleRepeat(interval: 0.1))
        XCTAssertTrue(state.isRepeating)

        // Second timer fire continues repeating key 1.
        let secondFire = state.timerFired(isSessionActive: true)
        XCTAssertEqual(secondFire.repeatKeyID, 1)
        XCTAssertEqual(secondFire.nextSchedule, .scheduleRepeat(interval: 0.1))

        // Pressing another repeatable key (e.g. Shift+Tab or Right arrow) replaces active key & resets delay.
        XCTAssertEqual(
            state.keyPressed(id: 2, isRepeatable: true, isSessionActive: true),
            .scheduleInitial(delay: 0.4)
        )
        // Releasing old key 1 does NOT cancel new active key 2.
        XCTAssertEqual(state.keyReleased(id: 1), .none)
        XCTAssertEqual(state.activeKeyID, 2)

        // Releasing active key 2 cancels timer.
        XCTAssertEqual(state.keyReleased(id: 2), .cancel)
        XCTAssertNil(state.activeKeyID)
        XCTAssertFalse(state.isRepeating)

        // Pressing non-repeatable key (Escape) cancels active repeat.
        XCTAssertEqual(
            state.keyPressed(id: 1, isRepeatable: true, isSessionActive: true),
            .scheduleInitial(delay: 0.4)
        )
        XCTAssertEqual(
            state.keyPressed(id: 12, isRepeatable: false, isSessionActive: true),
            .cancel
        )
        XCTAssertNil(state.activeKeyID)

        // Ending session cancels any held repeat.
        XCTAssertEqual(
            state.keyPressed(id: 1, isRepeatable: true, isSessionActive: true),
            .scheduleInitial(delay: 0.4)
        )
        XCTAssertEqual(state.endSession(), .cancel)
        XCTAssertNil(state.activeKeyID)
        XCTAssertEqual(state.endSession(), .none)
    }
}

final class SwitcherGridGeometryTests: XCTestCase {
    func testTileIndexAccountsForVerticalScrollOffset() {
        let cols = 4
        let itemCount = 24 // 6 rows
        let panelSize = SwitcherGridGeometry.panelSize(forItemCount: itemCount, columns: cols, maxHeight: 300)
        let panelFrame = CGRect(x: 100, y: 200, width: panelSize.width, height: panelSize.height)
        let rowStep = SwitcherGridGeometry.tileHeight + SwitcherGridGeometry.spacing // 114
        let colStep = SwitcherGridGeometry.tileWidth + SwitcherGridGeometry.spacing  // 158

        // Screen point centered over the top-left visible tile slot (col 0, top visible row).
        let topSlotPoint = CGPoint(
            x: panelFrame.minX + SwitcherGridGeometry.padding + 20,
            y: panelFrame.maxY - SwitcherGridGeometry.padding - 20
        )

        // At scrollOffsetY = 0, top-left slot is item 0.
        XCTAssertEqual(
            SwitcherGridGeometry.tileIndex(
                atScreenPoint: topSlotPoint,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: 0
            ),
            0
        )

        // Scrolled down by 1 full row (114pt): same screen point hits row 1, col 0 -> index 4.
        XCTAssertEqual(
            SwitcherGridGeometry.tileIndex(
                atScreenPoint: topSlotPoint,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: rowStep
            ),
            4
        )

        // Scrolled down by 3 full rows: col 2 in top visible slot hits row 3, col 2 -> index 14.
        let topCol2Point = CGPoint(
            x: panelFrame.minX + SwitcherGridGeometry.padding + 2 * colStep + 20,
            y: panelFrame.maxY - SwitcherGridGeometry.padding - 20
        )
        XCTAssertEqual(
            SwitcherGridGeometry.tileIndex(
                atScreenPoint: topCol2Point,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: 3 * rowStep
            ),
            14
        )

        // Top padding when unscrolled returns nil.
        let topPaddingPoint = CGPoint(
            x: panelFrame.minX + SwitcherGridGeometry.padding + 20,
            y: panelFrame.maxY - 6
        )
        XCTAssertNil(
            SwitcherGridGeometry.tileIndex(
                atScreenPoint: topPaddingPoint,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: 0
            )
        )

        // Same point near top edge when scrolled down by 1 row hits peeking bottom edge of row 0.
        XCTAssertEqual(
            SwitcherGridGeometry.tileIndex(
                atScreenPoint: topPaddingPoint,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: rowStep
            ),
            0
        )

        // Point outside itemCount returns nil.
        XCTAssertNil(
            SwitcherGridGeometry.tileIndex(
                atScreenPoint: topSlotPoint,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: 6 * rowStep
            )
        )
    }

    func testHitTestDistinguishesTopRightCloseButtonFromTileBody() {
        let cols = 3
        let itemCount = 9
        let panelSize = SwitcherGridGeometry.panelSize(forItemCount: itemCount, columns: cols, maxHeight: 400)
        let panelFrame = CGRect(x: 100, y: 100, width: panelSize.width, height: panelSize.height)
        let rowStep = SwitcherGridGeometry.tileHeight + SwitcherGridGeometry.spacing
        let colStep = SwitcherGridGeometry.tileWidth + SwitcherGridGeometry.spacing

        // Top-right corner of tile (row 0, col 1 -> index 1) hits closeButton(1).
        let tile1ClosePoint = CGPoint(
            x: panelFrame.minX + SwitcherGridGeometry.padding + colStep + SwitcherGridGeometry.tileWidth - 12,
            y: panelFrame.maxY - SwitcherGridGeometry.padding - 12
        )
        XCTAssertEqual(
            SwitcherGridGeometry.hitTest(
                atScreenPoint: tile1ClosePoint,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: 0
            ),
            .closeButton(index: 1)
        )

        // Same screen point when scrolled down 1 full row hits closeButton(4) (row 1, col 1).
        XCTAssertEqual(
            SwitcherGridGeometry.hitTest(
                atScreenPoint: tile1ClosePoint,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: rowStep
            ),
            .closeButton(index: 4)
        )

        // Center of tile 1 hits tile(1), not closeButton.
        let tile1Center = CGPoint(
            x: panelFrame.minX + SwitcherGridGeometry.padding + colStep + SwitcherGridGeometry.tileWidth / 2,
            y: panelFrame.maxY - SwitcherGridGeometry.padding - SwitcherGridGeometry.tileHeight / 2
        )
        XCTAssertEqual(
            SwitcherGridGeometry.hitTest(
                atScreenPoint: tile1Center,
                panelFrame: panelFrame,
                itemCount: itemCount,
                columns: cols,
                scrollOffsetY: 0
            ),
            .tile(index: 1)
        )
    }

    func testSwitcherSessionRemoveItemInPlaceAndCancelWhenLastRemoved() {
        var session = SwitcherSession()
        let items = [
            WindowItem(metadata: makeWindow(id: 1, pid: 10, title: "A")),
            WindowItem(metadata: makeWindow(id: 2, pid: 20, title: "B")),
            WindowItem(metadata: makeWindow(id: 3, pid: 30, title: "C")),
        ]
        XCTAssertEqual(session.begin(items: items, direction: .forward, quickTapEnabled: false), .showPanel)
        XCTAssertEqual(session.selectedIndex, 1) // "B"

        // Removing item BEFORE selection ("A") keeps "B" selected at index 0.
        XCTAssertEqual(session.removeItem(id: WindowID(1)), .selectionChanged)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.items.map(\.id), [WindowID(2), WindowID(3)])
        XCTAssertEqual(session.selectedIndex, 0)
        XCTAssertEqual(session.selectedItem?.id, WindowID(2))

        // Removing currently selected item ("B") keeps session open and advances to "C".
        XCTAssertEqual(session.removeItem(id: WindowID(2)), .selectionChanged)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.items.map(\.id), [WindowID(3)])
        XCTAssertEqual(session.selectedIndex, 0)
        XCTAssertEqual(session.selectedItem?.id, WindowID(3))

        // Removing the final remaining item ("C") cancels the session cleanly.
        XCTAssertEqual(session.removeItem(id: WindowID(3)), .cancel)
        XCTAssertFalse(session.isActive)
        XCTAssertTrue(session.items.isEmpty)
    }
}

final class AccessibilityPermissionHealthTrackerTests: XCTestCase {
    func testRequiresThreeConsecutiveFailuresAcrossAtLeastTwoDistinctPIDs() {
        var tracker = AccessibilityPermissionHealthTracker()

        // 5 consecutive `.apiDisabled` from ONE misbehaving app must NOT trigger stale state.
        for _ in 0..<5 {
            XCTAssertFalse(tracker.recordAPIDisabled(pid: 1001))
        }
        XCTAssertFalse(tracker.isSuspectedStale)
        XCTAssertEqual(tracker.affectedPIDs, [1001])

        // A single healthy AX call resets streak and affected PIDs.
        XCTAssertFalse(tracker.recordHealthyAXCall())
        XCTAssertEqual(tracker.consecutiveAPIDisabledCount, 0)
        XCTAssertTrue(tracker.affectedPIDs.isEmpty)

        // 2 consecutive failures from 2 distinct PIDs is still below the 3-failure threshold.
        XCTAssertFalse(tracker.recordAPIDisabled(pid: 1001))
        XCTAssertFalse(tracker.recordAPIDisabled(pid: 2002))
        XCTAssertFalse(tracker.isSuspectedStale)

        // 3rd consecutive failure (with >= 2 distinct PIDs) transitions to suspected stale.
        XCTAssertTrue(tracker.recordAPIDisabled(pid: 2002))
        XCTAssertTrue(tracker.isSuspectedStale)

        // Further failures do not re-trigger the transition.
        XCTAssertFalse(tracker.recordAPIDisabled(pid: 3003))
        XCTAssertTrue(tracker.isSuspectedStale)

        // Healthy AX call clears suspected stale and returns true for recovery transition.
        XCTAssertTrue(tracker.recordHealthyAXCall())
        XCTAssertFalse(tracker.isSuspectedStale)
        XCTAssertEqual(tracker.consecutiveAPIDisabledCount, 0)
        XCTAssertTrue(tracker.affectedPIDs.isEmpty)
    }
}

final class WindowlessAppResolverTests: XCTestCase {
    func testEmitsOnlyForWindowlessAppsRespectingNormalMinimizedAndProvisionalWindows() {
        var store = WindowListStore(filterConfig: WindowFilterConfig(includeMinimized: true, includeWindowlessApps: true, selfPID: 999))
        // App 100: normal visible window
        store.upsert(makeWindow(id: 1, pid: 100, bundleID: "com.example.normal", appName: "Normal", title: "Doc"))
        // App 200: minimized window (still counts as having a listed window when includeMinimized=true)
        store.upsert(makeWindow(id: 2, pid: 200, bundleID: "com.example.min", appName: "MinApp", title: "Min", isMinimized: true))
        // App 300: provisional window (handle unresolved yet -> still counts as having a window!)
        var provisional = makeWindow(id: 3, pid: 300, bundleID: "com.example.prov", appName: "ProvApp", title: "ProvApp")
        provisional.isProvisional = true
        store.upsert(provisional)

        let listedWindows = store.orderedWindows()
        let runningApps = [
            RunningRegularApp(pid: 100, bundleIdentifier: "com.example.normal", appName: "Normal", lastActivatedAt: 50),
            RunningRegularApp(pid: 200, bundleIdentifier: "com.example.min", appName: "MinApp", lastActivatedAt: 40),
            RunningRegularApp(pid: 300, bundleIdentifier: "com.example.prov", appName: "ProvApp", lastActivatedAt: 30),
            RunningRegularApp(pid: 400, bundleIdentifier: "com.tencent.xinWeChat", appName: "微信", lastActivatedAt: 60),
            RunningRegularApp(pid: 999, bundleIdentifier: "io.tabhop.TabHop", appName: "TabHop", lastActivatedAt: 70),
        ]

        let appEntries = WindowlessAppResolver.appEntries(
            runningRegularApps: runningApps,
            listedWindows: listedWindows,
            config: store.filterConfig
        )

        XCTAssertEqual(appEntries.count, 1)
        XCTAssertEqual(appEntries[0].pid, 400)
        XCTAssertEqual(appEntries[0].id, WindowID.forAppEntry(pid: 400))
        XCTAssertTrue(appEntries[0].id.isAppEntryID)
        XCTAssertTrue(appEntries[0].isAppEntry)
        XCTAssertNil(appEntries[0].windowNumber)
        XCTAssertEqual(appEntries[0].displayTitle, "微信")
        XCTAssertEqual(appEntries[0].appBadgeText, "应用")
        XCTAssertNil(appEntries[0].spaceBadgeText)

        // Combined list places app entries strictly after all window entries (including minimized).
        let combined = listedWindows + appEntries
        XCTAssertEqual(combined.map(\.pid), [100, 300, 200, 400])
        XCTAssertFalse(combined[2].isAppEntry)
        XCTAssertTrue(combined[2].isMinimized)
        XCTAssertTrue(combined[3].isAppEntry)
    }

    func testExcludedAppsAndDisabledToggleSuppressAppEntries() {
        let runningApps = [
            RunningRegularApp(pid: 400, bundleIdentifier: "com.tencent.xinWeChat", appName: "微信", lastActivatedAt: 20),
            RunningRegularApp(pid: 500, bundleIdentifier: "com.apple.finder", appName: "访达", lastActivatedAt: 10),
        ]

        let excludedConfig = WindowFilterConfig(
            includeWindowlessApps: true,
            excludedBundleIDs: ["com.tencent.xinWeChat"]
        )
        let afterExclude = WindowlessAppResolver.appEntries(
            runningRegularApps: runningApps,
            listedWindows: [],
            config: excludedConfig
        )
        XCTAssertEqual(afterExclude.map(\.pid), [500])

        let disabledConfig = WindowFilterConfig(includeWindowlessApps: false)
        let afterDisable = WindowlessAppResolver.appEntries(
            runningRegularApps: runningApps,
            listedWindows: [],
            config: disabledConfig
        )
        XCTAssertTrue(afterDisable.isEmpty)
    }

    func testAppEntryDisappearsOnceWindowAppearsAndReappearsWhenWindowCloses() {
        var store = WindowListStore(filterConfig: WindowFilterConfig(includeWindowlessApps: true))
        let wechatApp = RunningRegularApp(pid: 400, bundleIdentifier: "com.tencent.xinWeChat", appName: "微信", lastActivatedAt: 100)

        // Initially no windows -> app entry shown.
        let before = WindowlessAppResolver.appEntries(
            runningRegularApps: [wechatApp],
            listedWindows: store.orderedWindows(),
            config: store.filterConfig
        )
        XCTAssertEqual(before.map(\.pid), [400])

        // Reopened window arrives -> app entry disappears automatically.
        store.upsert(makeWindow(id: 618, pid: 400, bundleID: "com.tencent.xinWeChat", appName: "微信", title: "微信"), promoteToFront: true)
        let whileOpen = WindowlessAppResolver.appEntries(
            runningRegularApps: [wechatApp],
            listedWindows: store.orderedWindows(),
            config: store.filterConfig
        )
        XCTAssertTrue(whileOpen.isEmpty)

        // Window closes again -> app entry returns.
        store.removeWindow(WindowID(618))
        let afterClose = WindowlessAppResolver.appEntries(
            runningRegularApps: [wechatApp],
            listedWindows: store.orderedWindows(),
            config: store.filterConfig
        )
        XCTAssertEqual(afterClose.map(\.pid), [400])
    }

    func testWeChatAppEntryShownWhenOnlyMiniProgramWindowsRemainOpen() {
        var store = WindowListStore(filterConfig: WindowFilterConfig(includeWindowlessApps: true))
        let wechatMain = RunningRegularApp(
            pid: 44969,
            bundleIdentifier: "com.tencent.xinWeChat",
            appName: "微信",
            lastActivatedAt: 200
        )
        let wechatClone = RunningRegularApp(
            pid: 46039,
            bundleIdentifier: "com.tencent.xinWeChat.clone1",
            appName: "微信",
            lastActivatedAt: 150
        )
        let chrome = RunningRegularApp(
            pid: 50000,
            bundleIdentifier: "com.google.Chrome",
            appName: "Google Chrome",
            lastActivatedAt: 180
        )

        // WeChat (44969) has 2 mini-program windows open, main window closed.
        store.upsert(makeWindow(id: 199036, pid: 44969, bundleID: "com.tencent.xinWeChat", appName: "微信", title: "人保寿险E服务"))
        store.upsert(makeWindow(id: 199046, pid: 44969, bundleID: "com.tencent.xinWeChat", appName: "微信", title: "北京京都儿童医院互联网医院"))
        // WeChat clone (46039) has 1 mini-program window open, main window closed.
        store.upsert(makeWindow(id: 199050, pid: 46039, bundleID: "com.tencent.xinWeChat.clone1", appName: "微信", title: "美团"))
        // Chrome (50000) has 2 normal web windows whose titles differ from "Google Chrome" -> must NOT get an app entry.
        store.upsert(makeWindow(id: 200001, pid: 50000, bundleID: "com.google.Chrome", appName: "Google Chrome", title: "GitHub"))
        store.upsert(makeWindow(id: 200002, pid: 50000, bundleID: "com.google.Chrome", appName: "Google Chrome", title: "Docs"))

        let entriesWhileMainClosed = WindowlessAppResolver.appEntries(
            runningRegularApps: [wechatMain, wechatClone, chrome],
            listedWindows: store.orderedWindows(),
            config: store.filterConfig
        )
        XCTAssertEqual(entriesWhileMainClosed.map(\.pid), [44969, 46039])
        XCTAssertTrue(entriesWhileMainClosed.allSatisfy(\.isAppEntry))

        // Once WeChat 4.x main window (titled "Weixin") reopens on 44969, its app entry disappears,
        // while clone 46039 (still only showing a mini-program) keeps its app entry.
        store.upsert(makeWindow(id: 195435, pid: 44969, bundleID: "com.tencent.xinWeChat", appName: "微信", title: "Weixin"))
        let entriesAfterMainReopened = WindowlessAppResolver.appEntries(
            runningRegularApps: [wechatMain, wechatClone, chrome],
            listedWindows: store.orderedWindows(),
            config: store.filterConfig
        )
        XCTAssertEqual(entriesAfterMainReopened.map(\.pid), [46039])
    }

    func testMultipleAppEntriesSortByMostRecentActivationThenName() {
        let runningApps = [
            RunningRegularApp(pid: 1, bundleIdentifier: "com.example.c", appName: "Zeta", lastActivatedAt: nil),
            RunningRegularApp(pid: 2, bundleIdentifier: "com.example.a", appName: "Alpha", lastActivatedAt: 10.0),
            RunningRegularApp(pid: 3, bundleIdentifier: "com.example.b", appName: "Beta", lastActivatedAt: 50.0),
            RunningRegularApp(pid: 4, bundleIdentifier: "com.example.d", appName: "Echo", lastActivatedAt: nil),
            RunningRegularApp(pid: 5, bundleIdentifier: "com.example.e", appName: "Delta", lastActivatedAt: 30.0),
        ]

        let entries = WindowlessAppResolver.appEntries(
            runningRegularApps: runningApps,
            listedWindows: [],
            config: WindowFilterConfig(includeWindowlessApps: true)
        )

        // Expected: Beta (50) -> Delta (30) -> Alpha (10) -> Echo (nil, "Echo") -> Zeta (nil, "Zeta")
        XCTAssertEqual(entries.map(\.appName), ["Beta", "Delta", "Alpha", "Echo", "Zeta"])
    }

    func testLegacyPreferencesJSONWithoutIncludeWindowlessAppsDefaultsToTrue() throws {
        let legacyJSON = """
        {
          "shortcut": { "keyCode": 48, "modifiers": 1 },
          "includeMinimized": false,
          "excludedBundleIDs": ["com.example.skip"],
          "launchAtLogin": true
        }
        """
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.includeWindowlessApps)
        XCTAssertFalse(decoded.includeMinimized)
        XCTAssertEqual(decoded.excludedBundleIDs, ["com.example.skip"])
        XCTAssertTrue(decoded.launchAtLogin)
        XCTAssertTrue(decoded.appLabels.isEmpty)
    }
}

final class AppLabelResolverTests: XCTestCase {
    func testUnlabeledItemPreservesDefaultTitleAndSubtitle() {
        let mainWindow = WindowItem(
            id: WindowID(1),
            pid: 100,
            bundleIdentifier: "com.tencent.xinWeChat",
            appName: "微信",
            title: "微信",
            isMinimized: false
        )
        let resolvedMain = AppLabelResolver.resolve(item: mainWindow, labels: [:])
        XCTAssertEqual(resolvedMain.primaryTitle, "微信")
        XCTAssertNil(resolvedMain.secondarySubtitle)
        XCTAssertEqual(resolvedMain.effectiveAppName, "微信")
        XCTAssertEqual(resolvedMain.colorTag, .none)

        let chatWindow = WindowItem(
            id: WindowID(2),
            pid: 100,
            bundleIdentifier: "com.tencent.xinWeChat",
            appName: "微信",
            title: "产品群",
            isMinimized: false
        )
        let resolvedChat = AppLabelResolver.resolve(item: chatWindow, labels: [:])
        XCTAssertEqual(resolvedChat.primaryTitle, "产品群")
        XCTAssertEqual(resolvedChat.secondarySubtitle, "微信")
        XCTAssertEqual(resolvedChat.effectiveAppName, "微信")
        XCTAssertEqual(resolvedChat.colorTag, .none)
    }

    func testAliasReplacesAppNameOnMainWindowSubWindowAndAppEntry() {
        let labels: [String: AppCustomLabel] = [
            "com.tencent.xinWeChat": AppCustomLabel(alias: "微信·主号", color: .green),
            "com.tencent.xinWeChat.clone1": AppCustomLabel(alias: "微信·工作", color: .blue),
        ]

        // Main window whose title equals appName ("微信") promotes alias to primary line.
        let mainWin = WindowItem(
            id: WindowID(10),
            pid: 101,
            bundleIdentifier: "com.tencent.xinWeChat.clone1",
            appName: "微信",
            title: "微信",
            isMinimized: false
        )
        let resolvedMain = AppLabelResolver.resolve(item: mainWin, labels: labels)
        XCTAssertEqual(resolvedMain.primaryTitle, "微信·工作")
        XCTAssertNil(resolvedMain.secondarySubtitle)
        XCTAssertEqual(resolvedMain.effectiveAppName, "微信·工作")
        XCTAssertEqual(resolvedMain.colorTag, .blue)

        // Detached chat window keeps chat title as primary and shows alias as subtitle.
        let chatWin = WindowItem(
            id: WindowID(11),
            pid: 101,
            bundleIdentifier: "com.tencent.xinWeChat.clone1",
            appName: "微信",
            title: "产品群",
            isMinimized: false
        )
        let resolvedChat = AppLabelResolver.resolve(item: chatWin, labels: labels)
        XCTAssertEqual(resolvedChat.primaryTitle, "产品群")
        XCTAssertEqual(resolvedChat.secondarySubtitle, "微信·工作")
        XCTAssertEqual(resolvedChat.effectiveAppName, "微信·工作")
        XCTAssertEqual(resolvedChat.colorTag, .blue)

        // Windowless app entry shows alias on primary line with color tag.
        let appEntry = WindowItem(
            id: .forAppEntry(pid: 100),
            pid: 100,
            bundleIdentifier: "com.tencent.xinWeChat",
            appName: "微信",
            title: "",
            isMinimized: false,
            isAppEntry: true
        )
        let resolvedApp = AppLabelResolver.resolve(item: appEntry, labels: labels)
        XCTAssertEqual(resolvedApp.primaryTitle, "微信·主号")
        XCTAssertNil(resolvedApp.secondarySubtitle)
        XCTAssertEqual(resolvedApp.effectiveAppName, "微信·主号")
        XCTAssertEqual(resolvedApp.colorTag, .green)
    }

    func testColorOnlyLabelKeepsOriginalTitlesAndAppliesColor() {
        let labels = ["com.tencent.xinWeChat": AppCustomLabel(alias: "   ", color: .orange)]
        let item = WindowItem(
            id: WindowID(20),
            pid: 200,
            bundleIdentifier: "com.tencent.xinWeChat",
            appName: "微信",
            title: "微信",
            isMinimized: false
        )
        let resolved = AppLabelResolver.resolve(item: item, labels: labels)
        XCTAssertEqual(resolved.primaryTitle, "微信")
        XCTAssertNil(resolved.secondarySubtitle)
        XCTAssertEqual(resolved.colorTag, .orange)
    }

    func testSanitizedAndPreferencesCodableRoundTrip() throws {
        let raw: [String: AppCustomLabel] = [
            " com.tencent.xinWeChat ": AppCustomLabel(alias: " 微信·主号 ", color: .green),
            "com.example.empty": AppCustomLabel(alias: "  ", color: .none),
            "   ": AppCustomLabel(alias: "Invalid", color: .red),
            "com.example.colorOnly": AppCustomLabel(alias: "", color: .purple),
        ]
        let clean = AppLabelResolver.sanitized(raw)
        XCTAssertEqual(clean.count, 2)
        XCTAssertEqual(clean["com.tencent.xinWeChat"], AppCustomLabel(alias: "微信·主号", color: .green))
        XCTAssertEqual(clean["com.example.colorOnly"], AppCustomLabel(alias: "", color: .purple))

        let prefs = AppPreferences(appLabels: clean)
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        XCTAssertEqual(decoded.appLabels, clean)
    }
}
