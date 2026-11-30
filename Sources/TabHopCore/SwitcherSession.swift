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
        items = newItems

        if let previousSelectedID,
           let preservedIndex = newItems.firstIndex(where: { $0.id == previousSelectedID })
        {
            selectedIndex = preservedIndex
        } else {
            selectedIndex = min(selectedIndex, newItems.count - 1)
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
