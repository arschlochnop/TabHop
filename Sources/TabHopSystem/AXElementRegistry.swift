import ApplicationServices
import CoreGraphics
import Foundation
import os
import TabHopCore

public struct AXElementHandle: @unchecked Sendable {
    public let pid: pid_t
    public let windowNumber: CGWindowID?
    public let element: AXUIElement

    public init(pid: pid_t, windowNumber: CGWindowID?, element: AXUIElement) {
        self.pid = pid
        self.windowNumber = windowNumber
        self.element = element
    }
}

public final class AXElementRegistry: Sendable {
    private final class ElementKey: Hashable, @unchecked Sendable {
        let pid: pid_t
        let element: AXUIElement

        init(pid: pid_t, element: AXUIElement) {
            self.pid = pid
            self.element = element
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(pid)
            hasher.combine(CFHash(element))
        }

        static func == (lhs: ElementKey, rhs: ElementKey) -> Bool {
            lhs.pid == rhs.pid && CFEqual(lhs.element, rhs.element)
        }
    }

    private struct Entry: @unchecked Sendable {
        let key: ElementKey
        let windowNumber: CGWindowID?
    }

    private struct State: @unchecked Sendable {
        // Synthetic IDs for fallback mode start above UInt32.max so they never collide with CGWindowID.
        var nextSyntheticID: UInt64 = (1 << 32) + 1
        var keyToID: [ElementKey: WindowID] = [:]
        var idToEntry: [WindowID: Entry] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Registers an AXUIElement bound 1:1 to a system CGWindowID (full mode).
    @discardableResult
    public func register(element: AXUIElement, pid: pid_t, windowNumber: CGWindowID) -> WindowID {
        let id = WindowID(UInt64(windowNumber))
        let key = ElementKey(pid: pid, element: element)
        lock.withLock { state in
            if let old = state.idToEntry[id] {
                state.keyToID.removeValue(forKey: old.key)
            }
            if let oldIDForKey = state.keyToID[key], oldIDForKey != id {
                state.idToEntry.removeValue(forKey: oldIDForKey)
            }
            state.keyToID[key] = id
            state.idToEntry[id] = Entry(key: key, windowNumber: windowNumber)
        }
        return id
    }

    /// Fallback registration using CFEqual/CFHash when CGWindowID is unavailable.
    public func id(for element: AXUIElement, pid: pid_t) -> WindowID {
        let key = ElementKey(pid: pid, element: element)
        return lock.withLock { state in
            if let existing = state.keyToID[key] {
                return existing
            }
            let assigned = WindowID(state.nextSyntheticID)
            state.nextSyntheticID &+= 1
            state.keyToID[key] = assigned
            state.idToEntry[assigned] = Entry(key: key, windowNumber: nil)
            return assigned
        }
    }

    public func existingID(for element: AXUIElement, pid: pid_t) -> WindowID? {
        let key = ElementKey(pid: pid, element: element)
        return lock.withLock { state in
            state.keyToID[key]
        }
    }

    public func element(for id: WindowID) -> AXElementHandle? {
        lock.withLock { state in
            guard let entry = state.idToEntry[id] else { return nil }
            return AXElementHandle(pid: entry.key.pid, windowNumber: entry.windowNumber, element: entry.key.element)
        }
    }

    public func element(forWindowNumber windowNumber: CGWindowID) -> AXElementHandle? {
        element(for: WindowID(UInt64(windowNumber)))
    }

    public func handles(forPID pid: pid_t) -> [WindowID: AXElementHandle] {
        lock.withLock { state in
            var result: [WindowID: AXElementHandle] = [:]
            for (id, entry) in state.idToEntry where entry.key.pid == pid {
                result[id] = AXElementHandle(
                    pid: entry.key.pid,
                    windowNumber: entry.windowNumber,
                    element: entry.key.element
                )
            }
            return result
        }
    }

    public func remove(id: WindowID) {
        lock.withLock { state in
            guard let entry = state.idToEntry.removeValue(forKey: id) else { return }
            state.keyToID.removeValue(forKey: entry.key)
        }
    }

    public func removeAll(forPID pid: pid_t) {
        lock.withLock { state in
            let ids = state.idToEntry.compactMap { $0.value.key.pid == pid ? $0.key : nil }
            for id in ids {
                if let entry = state.idToEntry.removeValue(forKey: id) {
                    state.keyToID.removeValue(forKey: entry.key)
                }
            }
        }
    }

    public func removeAll() {
        lock.withLock { state in
            state.keyToID.removeAll()
            state.idToEntry.removeAll()
        }
    }
}
