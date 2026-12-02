import Foundation

public struct WindowListStore: Sendable {
    public var filterConfig: WindowFilterConfig

    private var records: [WindowID: WindowMetadata] = [:]
    private var mruOrder: [WindowID] = []

    public init(filterConfig: WindowFilterConfig = WindowFilterConfig()) {
        self.filterConfig = filterConfig
    }

    public var trackedCount: Int {
        records.count
    }

    public var allTrackedIDs: Set<WindowID> {
        Set(records.keys)
    }

    public func record(for id: WindowID) -> WindowMetadata? {
        records[id]
    }

    public mutating func seedInitialWindows(_ windows: [WindowMetadata], zOrderedIDs: [WindowID]) {
        records.removeAll(keepingCapacity: true)
        mruOrder.removeAll(keepingCapacity: true)

        for window in windows {
            records[window.id] = window
        }

        var seen = Set<WindowID>()
        for id in zOrderedIDs where records[id] != nil && seen.insert(id).inserted {
            mruOrder.append(id)
        }
        for window in windows where seen.insert(window.id).inserted {
            mruOrder.append(window.id)
        }
    }

    public mutating func upsert(_ window: WindowMetadata, promoteToFront: Bool = false) {
        let existed = records[window.id] != nil
        records[window.id] = window

        if promoteToFront {
            moveToFrontInMRU(window.id)
        } else if !existed {
            mruOrder.append(window.id)
        }
    }

    /// Promotes a window to the front of MRU order.
    /// Pass `isOwnerAppActive: false` when handling background app focus notifications so an
    /// inactive app cannot hijack MRU position 0.
    public mutating func promoteToFront(_ id: WindowID, isOwnerAppActive: Bool = true) {
        guard isOwnerAppActive, records[id] != nil else { return }
        moveToFrontInMRU(id)
    }

    public mutating func updateTitle(id: WindowID, title: String) {
        records[id]?.title = title
    }

    public mutating func updateMinimized(id: WindowID, isMinimized: Bool) {
        records[id]?.isMinimized = isMinimized
    }

    public mutating func updateFrameAndSpace(
        id: WindowID,
        frame: WindowRect,
        isOnCurrentSpace: Bool,
        spaceLocation: WindowSpaceLocation? = nil
    ) {
        records[id]?.frame = frame
        records[id]?.isOnCurrentSpace = isOnCurrentSpace
        if let spaceLocation {
            records[id]?.spaceLocation = spaceLocation
        }
    }

    public mutating func updateSpaceLocation(id: WindowID, spaceLocation: WindowSpaceLocation) {
        records[id]?.spaceLocation = spaceLocation
        records[id]?.isOnCurrentSpace = spaceLocation.isOnCurrentSpace
    }

    public mutating func setAppHidden(pid: Int32, isHidden: Bool) {
        for id in records.keys where records[id]?.pid == pid {
            records[id]?.isAppHidden = isHidden
        }
    }

    public mutating func removeWindow(_ id: WindowID) {
        records.removeValue(forKey: id)
        mruOrder.removeAll { $0 == id }
    }

    public mutating func removeAllWindows(forPID pid: Int32) {
        let removedIDs = Set(records.values.filter { $0.pid == pid }.map(\.id))
        guard !removedIDs.isEmpty else { return }
        for id in removedIDs {
            records.removeValue(forKey: id)
        }
        mruOrder.removeAll { removedIDs.contains($0) }
    }

    public mutating func reconcileAppWindows(pid: Int32, windows: [WindowMetadata], focusedID: WindowID? = nil) {
        let incomingIDs = Set(windows.map(\.id))
        let existingPIDIDs = records.values.filter { $0.pid == pid }.map(\.id)

        for id in existingPIDIDs where !incomingIDs.contains(id) {
            records.removeValue(forKey: id)
        }
        mruOrder.removeAll { records[$0] == nil }

        for window in windows {
            let existed = records[window.id] != nil
            records[window.id] = window
            if !existed {
                mruOrder.append(window.id)
            }
        }

        if let focusedID, records[focusedID] != nil {
            moveToFrontInMRU(focusedID)
        }
    }

    public mutating func reconcileAllWindows(
        _ windows: [WindowMetadata],
        zOrderedIDs: [WindowID]? = nil,
        focusedID: WindowID? = nil
    ) {
        let incomingByID = Dictionary(
            windows.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        records = incomingByID

        var nextOrder: [WindowID] = []
        nextOrder.reserveCapacity(windows.count)
        var seen = Set<WindowID>()

        // Preserve existing MRU relative order for windows that survived.
        for id in mruOrder where incomingByID[id] != nil && seen.insert(id).inserted {
            nextOrder.append(id)
        }

        // Append newly discovered windows following Z-order if available.
        if let zOrderedIDs {
            for id in zOrderedIDs where incomingByID[id] != nil && seen.insert(id).inserted {
                nextOrder.append(id)
            }
        }

        for window in windows where seen.insert(window.id).inserted {
            nextOrder.append(window.id)
        }

        mruOrder = nextOrder

        if let focusedID, records[focusedID] != nil {
            moveToFrontInMRU(focusedID)
        }
    }

    public func orderedWindows() -> [WindowItem] {
        var active: [WindowItem] = []
        var minimized: [WindowItem] = []

        for id in mruOrder {
            guard let record = records[id] else { continue }
            guard WindowFilter.shouldInclude(record, config: filterConfig) else { continue }

            let item = WindowItem(metadata: record)
            if item.isMinimized {
                minimized.append(item)
            } else {
                active.append(item)
            }
        }

        return active + minimized
    }

    private mutating func moveToFrontInMRU(_ id: WindowID) {
        if let existingIndex = mruOrder.firstIndex(of: id) {
            if existingIndex == 0 {
                return
            }
            mruOrder.remove(at: existingIndex)
        }
        mruOrder.insert(id, at: 0)
    }
}
