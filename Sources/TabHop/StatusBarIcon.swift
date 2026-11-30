import AppKit

/// Draws TabHop's own geometric menu bar icon using CoreGraphics only (no Apple symbols or assets).
enum StatusBarIcon {
    static func makeNormalIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            // Back window card (top-left)
            let backRect = NSRect(x: 2.0, y: 6.5, width: 9.5, height: 8.5)
            let backPath = NSBezierPath(roundedRect: backRect, xRadius: 2.0, yRadius: 2.0)
            backPath.lineWidth = 1.4
            backPath.stroke()

            // Front window card (bottom-right), solid mask behind it to look crisp
            let frontRect = NSRect(x: 6.5, y: 2.5, width: 9.5, height: 8.5)
            let clearPath = NSBezierPath(roundedRect: frontRect.insetBy(dx: -0.7, dy: -0.7), xRadius: 2.4, yRadius: 2.4)
            NSGraphicsContext.current?.compositingOperation = .clear
            clearPath.fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver

            let frontPath = NSBezierPath(roundedRect: frontRect, xRadius: 2.0, yRadius: 2.0)
            frontPath.lineWidth = 1.5
            frontPath.stroke()

            // Title bar accent inside front card
            let barRect = NSRect(x: 8.3, y: 8.2, width: 5.9, height: 1.4)
            NSBezierPath(roundedRect: barRect, xRadius: 0.7, yRadius: 0.7).fill()

            return true
        }
        image.isTemplate = true
        return image
    }

    static func makePermissionWarningIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let strokeColor = NSColor.labelColor
            strokeColor.setStroke()
            strokeColor.setFill()

            let backRect = NSRect(x: 2.0, y: 6.5, width: 9.5, height: 8.5)
            let backPath = NSBezierPath(roundedRect: backRect, xRadius: 2.0, yRadius: 2.0)
            backPath.lineWidth = 1.4
            backPath.stroke()

            let frontRect = NSRect(x: 6.5, y: 2.5, width: 9.5, height: 8.5)
            let frontPath = NSBezierPath(roundedRect: frontRect, xRadius: 2.0, yRadius: 2.0)
            frontPath.lineWidth = 1.4
            frontPath.stroke()

            // Amber warning dot with exclamation mark at top-right
            let badgeRect = NSRect(x: 10.5, y: 9.5, width: 7.0, height: 7.0)
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: badgeRect).fill()

            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: 13.45, y: 12.6, width: 1.1, height: 2.7), xRadius: 0.5, yRadius: 0.5).fill()
            NSBezierPath(ovalIn: NSRect(x: 13.4, y: 10.7, width: 1.2, height: 1.2)).fill()

            return true
        }
        image.isTemplate = false
        return image
    }
}
