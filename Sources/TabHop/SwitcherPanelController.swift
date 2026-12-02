import AppKit
import Observation
import SwiftUI
import TabHopCore

@MainActor
@Observable
final class SwitcherViewModel {
    var items: [WindowItem] = []
    var selectedIndex: Int = 0
    var maxColumns: Int = 1
    var panelSize: CGSize = CGSize(width: 180, height: 136)
    var scrollOffsetY: CGFloat = 0
    var sessionRevision: UInt64 = 0
    var iconProvider: (pid_t) -> NSImage? = { _ in nil }
    var onHoverIndex: ((Int) -> Void)?
    var onClickIndex: ((Int) -> Void)?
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
        .overlay(alignment: .topTrailing) {
            if let appBadge = item.appBadgeText {
                Text(appBadge)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color.accentColor.opacity(0.15))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.accentColor.opacity(0.4), lineWidth: 0.75)
                    )
                    .padding(6)
            } else if let badge = item.spaceBadgeText {
                Text(badge)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(0.10))
                    )
                    .padding(6)
            }
        }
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
    static let tileWidth: CGFloat = SwitcherGridGeometry.tileWidth
    static let tileHeight: CGFloat = SwitcherGridGeometry.tileHeight
    static let spacing: CGFloat = SwitcherGridGeometry.spacing
    static let padding: CGFloat = SwitcherGridGeometry.padding

    static func columns(forItemCount count: Int, screenVisibleWidth: CGFloat) -> Int {
        SwitcherGridGeometry.columns(forItemCount: count, screenVisibleWidth: screenVisibleWidth)
    }

    static func panelSize(forItemCount count: Int, columns: Int, maxHeight: CGFloat) -> CGSize {
        SwitcherGridGeometry.panelSize(forItemCount: count, columns: columns, maxHeight: maxHeight)
    }

    static func tileIndex(
        atScreenPoint screenPoint: NSPoint,
        panelFrame: NSRect,
        itemCount: Int,
        columns: Int,
        scrollOffsetY: CGFloat = 0
    ) -> Int? {
        SwitcherGridGeometry.tileIndex(
            atScreenPoint: screenPoint,
            panelFrame: panelFrame,
            itemCount: itemCount,
            columns: columns,
            scrollOffsetY: scrollOffsetY
        )
    }
}

private struct SwitcherGridView: View {
    var viewModel: SwitcherViewModel

    var body: some View {
        let cols = Array(
            repeating: GridItem(.fixed(SwitcherLayout.tileWidth), spacing: SwitcherLayout.spacing),
            count: max(1, viewModel.maxColumns)
        )

        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: cols, alignment: .center, spacing: SwitcherLayout.spacing) {
                    ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { index, item in
                        WindowTileView(
                            item: item,
                            icon: viewModel.iconProvider(item.pid),
                            isSelected: index == viewModel.selectedIndex
                        )
                        .id(item.id)
                        .onHover { isHovering in
                            if isHovering {
                                viewModel.onHoverIndex?(index)
                            }
                        }
                        .onTapGesture {
                            viewModel.onClickIndex?(index)
                        }
                    }
                }
                .padding(SwitcherLayout.padding)
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, newOffset in
                viewModel.scrollOffsetY = newOffset
            }
            .onChange(of: viewModel.selectedIndex) { _, newIndex in
                scrollToSelected(proxy: proxy, index: newIndex)
            }
            .onChange(of: viewModel.sessionRevision) { _, _ in
                scrollToSelected(proxy: proxy, index: viewModel.selectedIndex)
            }
        }
        .frame(width: viewModel.panelSize.width, height: viewModel.panelSize.height)
        .background(VisualEffectBackground())
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
    }

    private func scrollToSelected(proxy: ScrollViewProxy, index: Int) {
        guard viewModel.items.indices.contains(index) else { return }
        proxy.scrollTo(viewModel.items[index].id)
    }
}

@MainActor
final class SwitcherPanelController {
    private let panel: NSPanel
    private let viewModel = SwitcherViewModel()
    private let hostingView: NSHostingView<SwitcherGridView>
    private var initialMouseLocation: NSPoint = .zero
    private var hasMouseMovedSinceShow = false
    private var globalMouseMoveMonitor: Any?
    private var localMouseMonitor: Any?

    var onHoverIndex: ((Int) -> Void)?
    var onClickIndex: ((Int) -> Void)?
    var onOutsideClick: (() -> Void)?

    var currentColumnCount: Int {
        max(1, viewModel.maxColumns)
    }

    init(iconProvider: @escaping (pid_t) -> NSImage?) {
        viewModel.iconProvider = iconProvider
        hostingView = NSHostingView(rootView: SwitcherGridView(viewModel: viewModel))
        hostingView.sizingOptions = []

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: 136),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.acceptsMouseMovedEvents = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovable = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.contentView = hostingView
        self.panel = p

        viewModel.onHoverIndex = { [weak self] index in
            self?.handleHover(index: index)
        }
        viewModel.onClickIndex = { [weak self] index in
            self?.onClickIndex?(index)
        }
    }

    var isVisible: Bool {
        panel.isVisible
    }

    func show(items: [WindowItem], selectedIndex: Int) {
        #if DEBUG
        let showStart = CFAbsoluteTimeGetCurrent()
        #endif
        initialMouseLocation = NSEvent.mouseLocation
        hasMouseMovedSinceShow = false
        viewModel.scrollOffsetY = 0
        viewModel.sessionRevision &+= 1
        let targetScreen = screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first
        applyLayout(items: items, selectedIndex: selectedIndex, on: targetScreen)
        panel.orderFrontRegardless()
        installMouseMonitors()
        #if DEBUG
        let showMs = (CFAbsoluteTimeGetCurrent() - showStart) * 1000.0
        NSLog("[TabHop DEBUG] panel.show -> orderFrontRegardless: %.2f ms (items=%d)", showMs, items.count)
        #endif
    }

    private func handleHover(index: Int) {
        if !hasMouseMovedSinceShow {
            let current = NSEvent.mouseLocation
            let distance = hypot(current.x - initialMouseLocation.x, current.y - initialMouseLocation.y)
            guard distance > 3.0 else { return }
            hasMouseMovedSinceShow = true
        }
        onHoverIndex?(index)
    }

    private func handleMouseMovedAtScreenLocation(_ screenPoint: NSPoint) {
        guard panel.isVisible else { return }
        if !hasMouseMovedSinceShow {
            let distance = hypot(screenPoint.x - initialMouseLocation.x, screenPoint.y - initialMouseLocation.y)
            guard distance > 3.0 else { return }
            hasMouseMovedSinceShow = true
        }
        if let index = SwitcherLayout.tileIndex(
            atScreenPoint: screenPoint,
            panelFrame: panel.frame,
            itemCount: viewModel.items.count,
            columns: viewModel.maxColumns,
            scrollOffsetY: viewModel.scrollOffsetY
        ) {
            onHoverIndex?(index)
        }
    }

    private func installMouseMonitors() {
        removeMouseMonitors()

        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            let eventType = event.type
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                let screenPoint = NSEvent.mouseLocation
                if eventType == .mouseMoved {
                    self.handleMouseMovedAtScreenLocation(screenPoint)
                } else if !self.panel.frame.contains(screenPoint) {
                    // Item 13c: Clicking outside the switcher cancels the session immediately so
                    // releasing the modifier does not yank focus back away from the clicked app.
                    self.onOutsideClick?()
                }
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            let screenPoint = NSEvent.mouseLocation
            if event.type == .mouseMoved {
                self.handleMouseMovedAtScreenLocation(screenPoint)
                return event
            }
            if event.type == .leftMouseDown {
                if let index = SwitcherLayout.tileIndex(
                    atScreenPoint: screenPoint,
                    panelFrame: self.panel.frame,
                    itemCount: self.viewModel.items.count,
                    columns: self.viewModel.maxColumns,
                    scrollOffsetY: self.viewModel.scrollOffsetY
                ) {
                    self.onClickIndex?(index)
                    return nil
                }
                if !self.panel.frame.contains(screenPoint) {
                    self.onOutsideClick?()
                }
            } else if event.type == .rightMouseDown, !self.panel.frame.contains(screenPoint) {
                self.onOutsideClick?()
            }
            return event
        }
    }

    private func removeMouseMonitors() {
        if let globalMouseMoveMonitor {
            NSEvent.removeMonitor(globalMouseMoveMonitor)
            self.globalMouseMoveMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    func update(items: [WindowItem], selectedIndex: Int) {
        guard panel.isVisible else { return }
        let countChanged = viewModel.items.count != items.count
        if countChanged {
            let currentScreen = panel.screen ?? screenUnderMouse() ?? NSScreen.main
            applyLayout(items: items, selectedIndex: selectedIndex, on: currentScreen)
        } else {
            viewModel.items = items
            viewModel.selectedIndex = selectedIndex
        }
    }

    func hide() {
        removeMouseMonitors()
        viewModel.scrollOffsetY = 0
        panel.orderOut(nil)
    }

    private func applyLayout(items: [WindowItem], selectedIndex: Int, on screen: NSScreen?) {
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let columns = SwitcherLayout.columns(forItemCount: items.count, screenVisibleWidth: visibleFrame.width)
        let size = SwitcherLayout.panelSize(
            forItemCount: items.count,
            columns: columns,
            maxHeight: visibleFrame.height * 0.78
        )

        viewModel.maxColumns = columns
        viewModel.panelSize = size
        viewModel.items = items
        viewModel.selectedIndex = selectedIndex

        let origin = CGPoint(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.layoutSubtreeIfNeeded()
    }

    private func screenUnderMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let exact = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return exact
        }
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
