import ApplicationServices
import Foundation
import os
import TabHopCore

public struct AXElementHandle: @unchecked Sendable {
    public let pid: pid_t
    public let element: AXUIElement

    public init(pid: pid_t, element: AXUIElement) {
        self.pid = pid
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

    private struct State: @unchecked Sendable {
        var nextID: UInt64 = 1
        var keyToID: [ElementKey: WindowID] = [:]
        var idToKey: [WindowID: ElementKey] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func id(for element: AXUIElement, pid: pid_t) -> WindowID {
        let key = ElementKey(pid: pid, element: element)
        return lock.withLock { state in
            if let existing = state.keyToID[key] {
                return existing
            }
            let assigned = WindowID(state.nextID)
            state.nextID &+= 1
            state.keyToID[key] = assigned
            state.idToKey[assigned] = key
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
            guard let key = state.idToKey[id] else { return nil }
            return AXElementHandle(pid: key.pid, element: key.element)
        }
    }

    public func remove(id: WindowID) {
        lock.withLock { state in
            guard let key = state.idToKey.removeValue(forKey: id) else { return }
            state.keyToID.removeValue(forKey: key)
        }
    }

    public func removeAll(forPID pid: pid_t) {
        lock.withLock { state in
            let ids = state.idToKey.compactMap { $0.value.pid == pid ? $0.key : nil }
            for id in ids {
                if let key = state.idToKey.removeValue(forKey: id) {
                    state.keyToID.removeValue(forKey: key)
                }
            }
        }
    }

    public func removeAll() {
        lock.withLock { state in
            state.keyToID.removeAll()
            state.idToKey.removeAll()
        }
    }
}
