import CoreGraphics
import Foundation

/// Pure layout & hit-testing geometry for the switcher tile grid, accounting for vertical scroll offset.
public enum SwitcherGridGeometry {
    public static let tileWidth: CGFloat = 148
    public static let tileHeight: CGFloat = 104
    public static let spacing: CGFloat = 10
    public static let padding: CGFloat = 16

    public static func columns(forItemCount count: Int, screenVisibleWidth: CGFloat) -> Int {
        guard count > 0 else { return 1 }
        let usableWidth = max(tileWidth + padding * 2, screenVisibleWidth * 0.84)
        let fitPerRow = max(1, Int((usableWidth - padding * 2 + spacing) / (tileWidth + spacing)))
        return min(count, fitPerRow)
    }

    public static func panelSize(forItemCount count: Int, columns: Int, maxHeight: CGFloat) -> CGSize {
        let safeCols = max(1, columns)
        let rows = max(1, Int(ceil(Double(count) / Double(safeCols))))
        let width = CGFloat(safeCols) * tileWidth + CGFloat(max(0, safeCols - 1)) * spacing + padding * 2
        let idealHeight = CGFloat(rows) * tileHeight + CGFloat(max(0, rows - 1)) * spacing + padding * 2
        let clampedHeight = min(idealHeight, max(tileHeight + padding * 2, maxHeight))
        return CGSize(width: width, height: clampedHeight)
    }

    /// Maps a point inside `panelFrame` (AppKit screen coordinates, bottom-left origin) to a tile index,
    /// incorporating the current vertical `scrollOffsetY` (`>= 0`, increasing as content scrolls down).
    public static func tileIndex(
        atScreenPoint screenPoint: CGPoint,
        panelFrame: CGRect,
        itemCount: Int,
        columns: Int,
        scrollOffsetY: CGFloat = 0
    ) -> Int? {
        guard itemCount > 0, columns > 0, panelFrame.contains(screenPoint) else { return nil }
        let localX = screenPoint.x - panelFrame.minX - padding
        let clampedScrollY = max(0, scrollOffsetY)
        let localYFromTop = (panelFrame.maxY - screenPoint.y) + clampedScrollY - padding
        guard localX >= 0, localYFromTop >= 0 else { return nil }

        let stepX = tileWidth + spacing
        let stepY = tileHeight + spacing
        let col = Int(localX / stepX)
        let row = Int(localYFromTop / stepY)
        guard col >= 0, col < columns, row >= 0 else { return nil }

        let offsetX = localX - CGFloat(col) * stepX
        let offsetY = localYFromTop - CGFloat(row) * stepY
        guard offsetX <= tileWidth, offsetY <= tileHeight else { return nil }

        let index = row * columns + col
        return index < itemCount ? index : nil
    }
}
