import Foundation

public struct SwitcherSession: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case pendingShow
        case visible
    }

    public enum Direction: Equatable, Sendable {
        case forward
        case backward
    }

    public enum VerticalDirection: Equatable, Sendable {
        case up
        case down
    }

    /// Specifies whether the caller knows the real currently focused window ID when starting a session.
    /// - `.known(id)`: if `items[0].id == id` (and `items.count > 1`), selects the 2nd item;
    ///   otherwise (e.g. desktop is focused, or the focused window isn't item 0) selects the 1st item.
    /// - `.unchecked`: legacy default (selects 2nd item when `items.count > 1`).
    public enum FocusedWindowContext: Equatable, Sendable {
        case known(WindowID?)
        case unchecked
    }

    public enum EventResult: Equatable, Sendable {
        case noop
        case armQuickTapTimer
        case showPanel
        case selectionChanged
        case commit(WindowItem)
        case cancel
    }

    public private(set) var phase: Phase = .idle
    public private(set) var items: [WindowItem] = []
    public private(set) var selectedIndex: Int = 0

    public init() {}

    public var isActive: Bool {
        phase != .idle
    }

    public var selectedItem: WindowItem? {
        guard phase != .idle, items.indices.contains(selectedIndex) else {
            return nil
        }
        return items[selectedIndex]
    }

    public mutating func begin(
        items: [WindowItem],
        direction: Direction = .forward,
        quickTapEnabled: Bool = true,
        focusedContext: FocusedWindowContext = .unchecked
    ) -> EventResult {
        guard !items.isEmpty else {
            reset()
            return .noop
        }

        self.items = items
        if items.count == 1 {
            selectedIndex = 0
        } else {
            switch direction {
            case .forward:
                switch focusedContext {
                case .unchecked:
                    selectedIndex = 1
                case .known(let focusedID):
                    selectedIndex = (focusedID != nil && items[0].id == focusedID) ? 1 : 0
                }
            case .backward:
                selectedIndex = items.count - 1
            }
        }

        if quickTapEnabled {
            phase = .pendingShow
            return .armQuickTapTimer
        } else {
            phase = .visible
            return .showPanel
        }
    }

    public mutating func step(_ direction: Direction) -> EventResult {
        guard phase != .idle, !items.isEmpty else {
            return .noop
        }

        let count = items.count
        switch direction {
        case .forward:
            selectedIndex = (selectedIndex + 1) % count
        case .backward:
            selectedIndex = (selectedIndex - 1 + count) % count
        }

        if phase == .pendingShow {
            phase = .visible
            return .showPanel
        }
        return .selectionChanged
    }

    public mutating func stepVertical(_ direction: VerticalDirection, columns: Int) -> EventResult {
        guard phase != .idle, !items.isEmpty else {
            return .noop
        }

        let cols = max(1, columns)
        let count = items.count
        let totalRows = (count + cols - 1) / cols
        guard totalRows > 1 else {
            if phase == .pendingShow {
                phase = .visible
                return .showPanel
            }
            return .noop
        }

        let row = selectedIndex / cols
        let col = selectedIndex % cols

        let targetIndex: Int
        switch direction {
        case .down:
            if row < totalRows - 1 {
                targetIndex = min(selectedIndex + cols, count - 1)
            } else {
                targetIndex = min(col, count - 1)
            }
        case .up:
            if row > 0 {
                targetIndex = selectedIndex - cols
            } else {
                let lastRowStart = (totalRows - 1) * cols
                targetIndex = min(lastRowStart + col, count - 1)
            }
        }

        let changed = targetIndex != selectedIndex
        selectedIndex = targetIndex

        if phase == .pendingShow {
            phase = .visible
            return .showPanel
        }
        return changed ? .selectionChanged : .noop
    }

    public mutating func select(index: Int) -> EventResult {
        guard phase != .idle, items.indices.contains(index) else {
            return .noop
        }
        guard selectedIndex != index else {
            return .noop
        }
        selectedIndex = index
        return .selectionChanged
    }

    public mutating func quickTapTimerFired() -> EventResult {
        guard phase == .pendingShow else {
            return .noop
        }
        phase = .visible
        return .showPanel
    }

    public mutating func updateItems(_ newItems: [WindowItem]) -> EventResult {
        guard phase != .idle else {
            return .noop
        }

        guard !newItems.isEmpty else {
            reset()
            return .cancel
        }

        let previousSelectedID = selectedItem?.id
        let incomingByID = Dictionary(
            newItems.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )

        // Item 12: Keep existing items in a stable order during an active session so tiles
        // never jump underneath the user's selection. Remove vanished windows, update titles/badges
        // in place, and append brand-new windows to the end.
        var merged: [WindowItem] = []
        merged.reserveCapacity(newItems.count)
        var seen = Set<WindowID>()

        for existing in items {
            if let updated = incomingByID[existing.id], seen.insert(existing.id).inserted {
                merged.append(updated)
            }
        }
        for incoming in newItems where seen.insert(incoming.id).inserted {
            merged.append(incoming)
        }

        guard !merged.isEmpty else {
            reset()
            return .cancel
        }

        let changed = (merged != items)
        items = merged

        let nextSelectedIndex: Int
        if let previousSelectedID,
           let preservedIndex = merged.firstIndex(where: { $0.id == previousSelectedID })
        {
            nextSelectedIndex = preservedIndex
        } else {
            nextSelectedIndex = min(selectedIndex, merged.count - 1)
        }
        let selectionMoved = (nextSelectedIndex != selectedIndex)
        selectedIndex = nextSelectedIndex

        return (changed || selectionMoved) ? .selectionChanged : .noop
    }

    public mutating func removeItem(id: WindowID) -> EventResult {
        guard phase != .idle else {
            return .noop
        }
        guard let removedIndex = items.firstIndex(where: { $0.id == id }) else {
            return .noop
        }

        items.remove(at: removedIndex)
        guard !items.isEmpty else {
            reset()
            return .cancel
        }

        if removedIndex < selectedIndex {
            selectedIndex -= 1
        } else if selectedIndex >= items.count {
            selectedIndex = items.count - 1
        }
        return .selectionChanged
    }

    public mutating func commit() -> EventResult {
        guard phase != .idle else {
            return .noop
        }
        let target = selectedItem
        reset()
        if let target {
            return .commit(target)
        }
        return .cancel
    }

    public mutating func cancel() -> EventResult {
        guard phase != .idle else {
            return .noop
        }
        reset()
        return .cancel
    }

    private mutating func reset() {
        phase = .idle
        items = []
        selectedIndex = 0
    }
}
