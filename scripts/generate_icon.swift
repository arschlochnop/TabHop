#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data? {
    let size = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        return nil
    }

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)

    // macOS icon safe inset (~9.5% margin around the squircle body)
    let inset = size * 0.095
    let bodyRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let cornerRadius = bodyRect.width * 0.225

    // Subtle outer shadow
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -size * 0.02),
        blur: size * 0.04,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28)
    )
    let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    cg.addPath(bodyPath)
    cg.setFillColor(CGColor(red: 0.09, green: 0.24, blue: 0.58, alpha: 1.0))
    cg.fillPath()
    cg.restoreGState()

    // Gradient background clipped to rounded square
    cg.saveGState()
    cg.addPath(bodyPath)
    cg.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.16, green: 0.50, blue: 0.96, alpha: 1.0),
        CGColor(red: 0.08, green: 0.24, blue: 0.66, alpha: 1.0),
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            gradient,
            start: CGPoint(x: bodyRect.minX, y: bodyRect.maxY),
            end: CGPoint(x: bodyRect.maxX, y: bodyRect.minY),
            options: []
        )
    }

    // Subtle top glow
    let glowColors = [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.18),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.0),
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            glow,
            start: CGPoint(x: bodyRect.midX, y: bodyRect.maxY),
            end: CGPoint(x: bodyRect.midX, y: bodyRect.midY),
            options: []
        )
    }

    // Inner subtle border
    cg.addPath(bodyPath)
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    cg.setLineWidth(max(1.0, size * 0.012))
    cg.strokePath()

    // Back window card (upper-left)
    let backRect = CGRect(
        x: bodyRect.minX + bodyRect.width * 0.16,
        y: bodyRect.minY + bodyRect.height * 0.37,
        width: bodyRect.width * 0.48,
        height: bodyRect.height * 0.42
    )
    let cardRadius = bodyRect.width * 0.08
    let backPath = CGPath(roundedRect: backRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
    cg.addPath(backPath)
    cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.26))
    cg.fillPath()
    cg.addPath(backPath)
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.72))
    cg.setLineWidth(max(1.0, size * 0.022))
    cg.strokePath()

    // Back window title line
    let backBar = CGRect(
        x: backRect.minX + backRect.width * 0.14,
        y: backRect.maxY - backRect.height * 0.26,
        width: backRect.width * 0.42,
        height: max(1.0, backRect.height * 0.11)
    )
    cg.addPath(CGPath(roundedRect: backBar, cornerWidth: backBar.height / 2, cornerHeight: backBar.height / 2, transform: nil))
    cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.65))
    cg.fillPath()

    // Front window card (lower-right) with elevation shadow
    let frontRect = CGRect(
        x: bodyRect.minX + bodyRect.width * 0.36,
        y: bodyRect.minY + bodyRect.height * 0.18,
        width: bodyRect.width * 0.48,
        height: bodyRect.height * 0.42
    )
    let frontPath = CGPath(roundedRect: frontRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -size * 0.018),
        blur: size * 0.045,
        color: CGColor(red: 0.03, green: 0.10, blue: 0.30, alpha: 0.42)
    )
    cg.addPath(frontPath)
    cg.setFillColor(CGColor(red: 0.98, green: 0.99, blue: 1.0, alpha: 0.98))
    cg.fillPath()
    cg.restoreGState()

    // Front window accent header bar
    let frontBar = CGRect(
        x: frontRect.minX + frontRect.width * 0.14,
        y: frontRect.maxY - frontRect.height * 0.27,
        width: frontRect.width * 0.56,
        height: max(1.2, frontRect.height * 0.13)
    )
    cg.addPath(CGPath(roundedRect: frontBar, cornerWidth: frontBar.height / 2, cornerHeight: frontBar.height / 2, transform: nil))
    cg.setFillColor(CGColor(red: 0.14, green: 0.42, blue: 0.90, alpha: 1.0))
    cg.fillPath()

    // Secondary content line inside front card
    let contentBar = CGRect(
        x: frontRect.minX + frontRect.width * 0.14,
        y: frontRect.minY + frontRect.height * 0.28,
        width: frontRect.width * 0.40,
        height: max(1.0, frontRect.height * 0.10)
    )
    cg.addPath(CGPath(roundedRect: contentBar, cornerWidth: contentBar.height / 2, cornerHeight: contentBar.height / 2, transform: nil))
    cg.setFillColor(CGColor(red: 0.14, green: 0.42, blue: 0.90, alpha: 0.32))
    cg.fillPath()

    // Clean hop arc jumping from top-right of back card down toward front card
    if pixelSize >= 32 {
        let arcStart = CGPoint(x: bodyRect.minX + bodyRect.width * 0.68, y: bodyRect.minY + bodyRect.height * 0.78)
        let arcEnd = CGPoint(x: bodyRect.minX + bodyRect.width * 0.80, y: bodyRect.minY + bodyRect.height * 0.65)
        let control = CGPoint(x: bodyRect.minX + bodyRect.width * 0.80, y: bodyRect.minY + bodyRect.height * 0.78)

        cg.setStrokeColor(CGColor(red: 0.82, green: 0.94, blue: 1.0, alpha: 0.95))
        cg.setLineWidth(max(1.5, size * 0.024))
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        cg.beginPath()
        cg.move(to: arcStart)
        cg.addQuadCurve(to: arcEnd, control: control)
        cg.strokePath()

        let headW = size * 0.030
        let headH = size * 0.032
        cg.beginPath()
        cg.move(to: CGPoint(x: arcEnd.x - headW, y: arcEnd.y + headH))
        cg.addLine(to: arcEnd)
        cg.addLine(to: CGPoint(x: arcEnd.x + headW, y: arcEnd.y + headH))
        cg.strokePath()
    }

    cg.restoreGState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, px) in specs {
    guard let data = renderIcon(pixelSize: px) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    try data.write(to: outputDir.appendingPathComponent(filename))
}
