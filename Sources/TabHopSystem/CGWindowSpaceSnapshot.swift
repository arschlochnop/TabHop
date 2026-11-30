import CoreGraphics
import Foundation
import TabHopCore

/// Captures on-screen window geometry & Z-order using public CoreGraphics API only.
/// Explicitly avoids reading `kCGWindowName`, so Screen Recording permission is never required.
public struct CGWindowSpaceSnapshot: Sendable {
    public struct Entry: Sendable {
        public let pid: Int32
        public let bounds: WindowRect
        public let zIndex: Int
    }

    public let entries: [Entry]
    private let entriesByPID: [Int32: [Entry]]

    public init(entries: [Entry]) {
        self.entries = entries
        self.entriesByPID = Dictionary(grouping: entries, by: \.pid)
    }

    public static func capture() -> CGWindowSpaceSnapshot {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return CGWindowSpaceSnapshot(entries: [])
        }

        var entries: [Entry] = []
        entries.reserveCapacity(rawList.count)

        for (index, info) in rawList.enumerated() {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else {
                continue
            }
            guard let pidNumber = info[kCGWindowOwnerPID as String] as? NSNumber else {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict)
            else {
                continue
            }
            if rect.width <= 1 || rect.height <= 1 {
                continue
            }

            let windowRect = WindowRect(
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                width: Double(rect.size.width),
                height: Double(rect.size.height)
            )
            entries.append(Entry(pid: pidNumber.int32Value, bounds: windowRect, zIndex: index))
        }

        return CGWindowSpaceSnapshot(entries: entries)
    }

    public func hasAnyOnScreenWindow(forPID pid: Int32) -> Bool {
        guard let list = entriesByPID[pid] else { return false }
        return !list.isEmpty
    }

    /// Matches an AX window's (pid, frame) against on-screen CGWindowList entries to determine
    /// both current-space visibility and front-to-back Z-order.
    public func matchOnScreenZIndex(
        pid: Int32,
        frame: WindowRect,
        usedZIndices: inout Set<Int>,
        tolerance: Double = 3.0
    ) -> Int? {
        guard let candidates = entriesByPID[pid] else { return nil }

        // First try exact-ish geometric match.
        for candidate in candidates where !usedZIndices.contains(candidate.zIndex) {
            if candidate.bounds.matchesApproximately(frame, tolerance: tolerance) {
                usedZIndices.insert(candidate.zIndex)
                return candidate.zIndex
            }
        }

        // Fallback: looser tolerance for titlebar/shadow rounding differences on some apps.
        for candidate in candidates where !usedZIndices.contains(candidate.zIndex) {
            if candidate.bounds.matchesApproximately(frame, tolerance: 12.0) {
                usedZIndices.insert(candidate.zIndex)
                return candidate.zIndex
            }
        }

        return nil
    }
}
