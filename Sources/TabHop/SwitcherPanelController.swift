import AppKit
import Observation
import SwiftUI
import TabHopCore

@MainActor
@Observable
final class SwitcherViewModel {
    var items: [WindowItem] = []
    var selectedIndex: Int = 0
    var maxColumns: Int = 6
    var iconProvider: (pid_t) -> NSImage? = { _ in nil }
}

private struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 16
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct WindowTileView: View {
    let item: WindowItem
    let icon: NSImage?
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 48, height: 48)
                        .opacity(item.isMinimized ? 0.55 : 1.0)
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.secondary.opacity(0.25))
                        .frame(width: 48, height: 48)
                }

                if item.isMinimized {
                    // Self-drawn tiny minimize pill badge
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.black.opacity(0.75))
                        .overlay(
                            Rectangle()
                                .fill(Color.white)
                                .frame(width: 8, height: 1.5)
                        )
                        .frame(width: 16, height: 12)
                        .offset(x: 4, y: 2)
                }
            }

            VStack(spacing: 2) {
                Text(item.displayTitle)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if item.displayTitle != item.appName {
                    Text(item.appName)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(width: SwitcherLayout.tileWidth, height: SwitcherLayout.tileHeight)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isSelected ? Color.accentColor.opacity(0.28) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.9) : Color.clear,
                    lineWidth: 2
                )
        )
        .contentShape(Rectangle())
    }
}

enum SwitcherLayout {
    static let tileWidth: CGFloat = 148
    static let tileHeight: CGFloat = 104
    static let spacing: CGFloat = 10
    static let padding: CGFloat = 16

    static func columns(forItemCount count: Int, screenVisibleWidth: CGFloat) -> Int {
        guard count > 0 else { return 1 }
        let usableWidth = max(tileWidth + padding * 2, screenVisibleWidth * 0.84)
        let fitPerRow = max(1, Int((usableWidth - padding * 2 + spacing) / (tileWidth + spacing)))
        return min(count, fitPerRow)
    }

    static func panelSize(forItemCount count: Int, columns: Int) -> CGSize {
        let safeCols = max(1, columns)
        let rows = max(1, Int(ceil(Double(count) / Double(safeCols))))
        let width = CGFloat(safeCols) * tileWidth + CGFloat(max(0, safeCols - 1)) * spacing + padding * 2
        let height = CGFloat(rows) * tileHeight + CGFloat(max(0, rows - 1)) * spacing + padding * 2
        return CGSize(width: width, height: height)
    }
}

private struct SwitcherGridView: View {
    var viewModel: SwitcherViewModel

    var body: some View {
        let cols = Array(
            repeating: GridItem(.fixed(SwitcherLayout.tileWidth), spacing: SwitcherLayout.spacing),
            count: max(1, viewModel.maxColumns)
        )

        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: cols, alignment: .center, spacing: SwitcherLayout.spacing) {
                ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { index, item in
                    WindowTileView(
                        item: item,
                        icon: viewModel.iconProvider(item.pid),
                        isSelected: index == viewModel.selectedIndex
                    )
                }
            }
            .padding(SwitcherLayout.padding)
        }
        .background(VisualEffectBackground())
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
    }
}

@MainActor
final class SwitcherPanelController {
    private let panel: NSPanel
    private let viewModel = SwitcherViewModel()
    private let hostingView: NSHostingView<SwitcherGridView>

    init(iconProvider: @escaping (pid_t) -> NSImage?) {
        viewModel.iconProvider = iconProvider
        hostingView = NSHostingView(rootView: SwitcherGridView(viewModel: viewModel))

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovable = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.contentView = hostingView
        self.panel = p
    }

    var isVisible: Bool {
        panel.isVisible
    }

    func show(items: [WindowItem], selectedIndex: Int) {
        let targetScreen = screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let columns = SwitcherLayout.columns(forItemCount: items.count, screenVisibleWidth: visibleFrame.width)
        viewModel.maxColumns = columns
        viewModel.items = items
        viewModel.selectedIndex = selectedIndex

        let size = SwitcherLayout.panelSize(forItemCount: items.count, columns: columns)
        let clampedHeight = min(size.height, max(SwitcherLayout.tileHeight + SwitcherLayout.padding * 2, visibleFrame.height * 0.78))
        let clampedSize = CGSize(width: size.width, height: clampedHeight)
        let origin = CGPoint(
            x: visibleFrame.midX - clampedSize.width / 2,
            y: visibleFrame.midY - clampedSize.height / 2
        )

        panel.setFrame(NSRect(origin: origin, size: clampedSize), display: true)
        panel.orderFrontRegardless()
    }

    func update(items: [WindowItem], selectedIndex: Int) {
        guard panel.isVisible else { return }
        let countChanged = viewModel.items.count != items.count
        viewModel.items = items
        viewModel.selectedIndex = selectedIndex

        if countChanged {
            let currentScreen = panel.screen ?? screenUnderMouse() ?? NSScreen.main
            let visibleFrame = currentScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let columns = SwitcherLayout.columns(forItemCount: items.count, screenVisibleWidth: visibleFrame.width)
            viewModel.maxColumns = columns
            let size = SwitcherLayout.panelSize(forItemCount: items.count, columns: columns)
            let clampedHeight = min(size.height, max(SwitcherLayout.tileHeight + SwitcherLayout.padding * 2, visibleFrame.height * 0.78))
            let clampedSize = CGSize(width: size.width, height: clampedHeight)
            let origin = CGPoint(
                x: visibleFrame.midX - clampedSize.width / 2,
                y: visibleFrame.midY - clampedSize.height / 2
            )
            panel.setFrame(NSRect(origin: origin, size: clampedSize), display: true)
        }
    }

    func hide() {
        panel.orderOut(nil)
    }

    private func screenUnderMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let exact = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return exact
        }
        // Fallback for boundary edge pixels on multi-monitor setups: pick nearest screen frame.
        return NSScreen.screens.min { lhs, rhs in
            squaredDistance(from: mouseLocation, to: lhs.frame) < squaredDistance(from: mouseLocation, to: rhs.frame)
        }
    }

    private func squaredDistance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}
