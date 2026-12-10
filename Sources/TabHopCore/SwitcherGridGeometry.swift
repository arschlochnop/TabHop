import CoreGraphics
import Foundation

/// Hit-test region inside the switcher grid.
public enum TileHitRegion: Equatable, Sendable {
    case tile(index: Int)
    case closeButton(index: Int)

    public var index: Int {
        switch self {
        case .tile(let index), .closeButton(let index):
            return index
        }
    }
}

/// Pure layout & hit-testing geometry for the switcher tile grid, accounting for vertical scroll offset
/// and the top-right hover close button hit area.
public enum SwitcherGridGeometry {
    public static let tileWidth: CGFloat = 148
    public static let tileHeight: CGFloat = 104
    public static let spacing: CGFloat = 10
    public static let padding: CGFloat = 16
    /// Visual diameter of the hover close button in the top-right corner of a tile.
    public static let closeButtonSize: CGFloat = 20
    /// Inset from the top and right edges of the tile for the visual close button.
    public static let closeButtonInset: CGFloat = 6
    /// Generous top-right square hit zone covering the button and corner margin so clicks on × never miss.
    public static let closeButtonHitSize: CGFloat = 30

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

    /// Maps a point inside `panelFrame` (AppKit screen coordinates, bottom-left origin) to either
    /// a tile's top-right close button or the tile body, accounting for vertical `scrollOffsetY`.
    public static func hitTest(
        atScreenPoint screenPoint: CGPoint,
        panelFrame: CGRect,
        itemCount: Int,
        columns: Int,
        scrollOffsetY: CGFloat = 0
    ) -> TileHitRegion? {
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
        guard index < itemCount else { return nil }

        if offsetX >= (tileWidth - closeButtonHitSize) && offsetY <= closeButtonHitSize {
            return .closeButton(index: index)
        }
        return .tile(index: index)
    }

    /// Convenience wrapper returning only the tile index regardless of whether the point is over × or body.
    public static func tileIndex(
        atScreenPoint screenPoint: CGPoint,
        panelFrame: CGRect,
        itemCount: Int,
        columns: Int,
        scrollOffsetY: CGFloat = 0
    ) -> Int? {
        hitTest(
            atScreenPoint: screenPoint,
            panelFrame: panelFrame,
            itemCount: itemCount,
            columns: columns,
            scrollOffsetY: scrollOffsetY
        )?.index
    }
}
