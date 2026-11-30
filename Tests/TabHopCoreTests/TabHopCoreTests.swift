import XCTest
@testable import TabHopCore

private func makeWindow(
    id: UInt64,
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
    isAppHidden: Bool = false
) -> WindowMetadata {
    WindowMetadata(
        id: WindowID(id),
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
        isAppHidden: isAppHidden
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

    func testFiltersNonStandardAndHiddenWindows() {
        let config = WindowFilterConfig(minimumWindowSize: 60)

        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 1, role: "AXApplication"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 2, subrole: "AXFloatingWindow"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 3, subrole: "AXSystemDialog"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 4, subrole: "AXSheet"), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 5, title: "   ", subrole: nil), config: config))
        XCTAssertTrue(WindowFilter.shouldInclude(makeWindow(id: 6, title: "SDL Game", subrole: nil), config: config))
        XCTAssertTrue(WindowFilter.shouldInclude(makeWindow(id: 7, title: "Preferences", subrole: "AXDialog"), config: config))
        // Fullscreen windows currently visible on screen are included; off-space fullscreen windows are excluded.
        XCTAssertTrue(WindowFilter.shouldInclude(makeWindow(id: 8, isFullScreen: true, isOnCurrentSpace: true), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 13, isFullScreen: true, isOnCurrentSpace: false), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 9, isAppHidden: true), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 10, isOnCurrentSpace: false), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 11, frame: WindowRect(x: 0, y: 0, width: 40, height: 300)), config: config))
        XCTAssertFalse(WindowFilter.shouldInclude(makeWindow(id: 12, frame: WindowRect(x: 0, y: 0, width: 300, height: 20)), config: config))
    }

    func testDisplayTitleFallback() {
        let item = WindowItem(metadata: makeWindow(id: 1, appName: "Terminal", title: "  "))
        XCTAssertEqual(item.displayTitle, "Terminal")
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

        store.promoteToFront(WindowID(2))
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(2), WindowID(3), WindowID(1)])

        store.promoteToFront(WindowID(1))
        XCTAssertEqual(store.orderedWindows().map(\.id), [WindowID(1), WindowID(2), WindowID(3)])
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

    func testReconcilePreservesMRUOrder() {
        var store = WindowListStore()
        store.seedInitialWindows(
            [
                makeWindow(id: 1, pid: 10, title: "A"),
                makeWindow(id: 2, pid: 20, title: "B"),
                makeWindow(id: 3, pid: 30, title: "C"),
            ],
            zOrderedIDs: [WindowID(1), WindowID(2), WindowID(3)]
        )
        store.promoteToFront(WindowID(3)) // MRU: 3, 1, 2

        store.reconcileAllWindows(
            [
                makeWindow(id: 2, pid: 20, title: "B-updated"),
                makeWindow(id: 3, pid: 30, title: "C"),
                makeWindow(id: 4, pid: 40, title: "D"),
            ],
            zOrderedIDs: [WindowID(4), WindowID(2), WindowID(3)]
        )

        let items = store.orderedWindows()
        XCTAssertEqual(items.map(\.id), [WindowID(3), WindowID(2), WindowID(4)])
        XCTAssertEqual(items[1].title, "B-updated")
    }

    func testExcludedAppsAndHiddenToggleOnStore() {
        var store = WindowListStore()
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

        let beginResult = session.begin(items: items, direction: .forward, quickTapEnabled: false)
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

    func testBackwardBeginAndSingleWindow() {
        var session = SwitcherSession()
        let items = sampleItems(3)

        _ = session.begin(items: items, direction: .backward, quickTapEnabled: false)
        XCTAssertEqual(session.selectedIndex, 2)
        _ = session.cancel()
        XCTAssertEqual(session.phase, .idle)

        let single = sampleItems(1)
        _ = session.begin(items: single, direction: .forward, quickTapEnabled: false)
        XCTAssertEqual(session.selectedIndex, 0)
        XCTAssertEqual(session.commit(), .commit(single[0]))
    }

    func testQuickTapBehavior() {
        var session = SwitcherSession()
        let items = sampleItems(3)

        XCTAssertEqual(session.begin(items: items, quickTapEnabled: true), .armQuickTapTimer)
        XCTAssertEqual(session.phase, .pendingShow)
        XCTAssertEqual(session.commit(), .commit(items[1]))
        XCTAssertEqual(session.phase, .idle)

        XCTAssertEqual(session.begin(items: items, quickTapEnabled: true), .armQuickTapTimer)
        XCTAssertEqual(session.quickTapTimerFired(), .showPanel)
        XCTAssertEqual(session.phase, .visible)
        XCTAssertEqual(session.cancel(), .cancel)

        XCTAssertEqual(session.begin(items: items, quickTapEnabled: true), .armQuickTapTimer)
        XCTAssertEqual(session.step(.forward), .showPanel)
        XCTAssertEqual(session.phase, .visible)
        XCTAssertEqual(session.selectedIndex, 2)
    }

    func testUpdateItemsDuringActiveSession() {
        var session = SwitcherSession()
        let items = sampleItems(4)
        _ = session.begin(items: items, quickTapEnabled: false)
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
