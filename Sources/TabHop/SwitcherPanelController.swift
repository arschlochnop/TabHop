import AppKit
import Observation
import SwiftUI
import TabHopCore

extension AppLabelColor {
    var swiftUIColor: Color? {
        switch self {
        case .none: return nil
        case .blue: return Color(nsColor: .systemBlue)
        case .green: return Color(nsColor: .systemGreen)
        case .orange: return Color(nsColor: .systemOrange)
        case .red: return Color(nsColor: .systemRed)
        case .purple: return Color(nsColor: .systemPurple)
        case .pink: return Color(nsColor: .systemPink)
        case .yellow: return Color(nsColor: .systemYellow)
        case .gray: return Color(nsColor: .systemGray)
        }
    }
}

struct AppLabelDotView: View {
    let color: Color
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(color)
            .overlay(
                Circle()
                    .strokeBorder(Color.white.opacity(0.45), lineWidth: 0.6)
            )
            .frame(width: size, height: size)
    }
}

@MainActor
@Observable
final class SwitcherViewModel {
    var items: [WindowItem] = []
    var appLabels: [String: AppCustomLabel] = [:]
    var selectedIndex: Int = 0
    var hoveredIndex: Int? = nil
    var isHoveringCloseButton: Bool = false
    var maxColumns: Int = 1
    var panelSize: CGSize = CGSize(width: 180, height: 136)
    var scrollOffsetY: CGFloat = 0
    var sessionRevision: UInt64 = 0
    var iconProvider: (pid_t) -> NSImage? = { _ in nil }
    var onHoverIndex: ((Int) -> Void)?
    var onClickIndex: ((Int) -> Void)?
    var onCloseIndex: ((Int) -> Void)?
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

private struct MinimalCloseMark: View {
    let isHighlighted: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(isHighlighted ? Color.red.opacity(0.84) : Color.primary.opacity(0.14))

            ZStack {
                Capsule(style: .continuous)
                    .fill(isHighlighted ? Color.white : Color.secondary)
                    .frame(width: 8.5, height: 1.5)
                    .rotationEffect(.degrees(45))
                Capsule(style: .continuous)
                    .fill(isHighlighted ? Color.white : Color.secondary)
                    .frame(width: 8.5, height: 1.5)
                    .rotationEffect(.degrees(-45))
            }
        }
        .frame(
            width: SwitcherGridGeometry.closeButtonSize,
            height: SwitcherGridGeometry.closeButtonSize
        )
        .animation(.easeOut(duration: 0.1), value: isHighlighted)
    }
}

private struct WindowTileView: View {
    let item: WindowItem
    let presentation: ResolvedTilePresentation
    let icon: NSImage?
    let isSelected: Bool
    let isHovered: Bool
    let isHoveringClose: Bool
    let onClose: () -> Void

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
                if let subtitle = presentation.secondarySubtitle {
                    Text(presentation.primaryTitle)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 4) {
                        if let dotColor = presentation.colorTag.swiftUIColor {
                            AppLabelDotView(color: dotColor, size: 6.5)
                        }
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    HStack(spacing: 4) {
                        if let dotColor = presentation.colorTag.swiftUIColor {
                            AppLabelDotView(color: dotColor, size: 7.5)
                        }
                        Text(presentation.primaryTitle)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(width: SwitcherLayout.tileWidth, height: SwitcherLayout.tileHeight)
        .overlay(alignment: .topTrailing) {
            ZStack(alignment: .topTrailing) {
                if isHovered {
                    Button(action: onClose) {
                        MinimalCloseMark(isHighlighted: isHoveringClose)
                    }
                    .buttonStyle(.plain)
                    .help(item.isAppEntry ? "退出 \(presentation.effectiveAppName)" : "关闭窗口")
                    .padding(SwitcherGridGeometry.closeButtonInset)
                    .transition(.opacity)
                } else if let appBadge = item.appBadgeText {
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
                        .transition(.opacity)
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
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: isHovered)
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

    static func hitTest(
        atScreenPoint screenPoint: NSPoint,
        panelFrame: NSRect,
        itemCount: Int,
        columns: Int,
        scrollOffsetY: CGFloat = 0
    ) -> TileHitRegion? {
        SwitcherGridGeometry.hitTest(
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
                        let isHovered = (viewModel.hoveredIndex == index)
                        let presentation = AppLabelResolver.resolve(item: item, labels: viewModel.appLabels)
                        WindowTileView(
                            item: item,
                            presentation: presentation,
                            icon: viewModel.iconProvider(item.pid),
                            isSelected: index == viewModel.selectedIndex,
                            isHovered: isHovered,
                            isHoveringClose: isHovered && viewModel.isHoveringCloseButton,
                            onClose: {
                                viewModel.onCloseIndex?(index)
                            }
                        )
                        .id(item.id)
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
    var onCloseIndex: ((Int) -> Void)?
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
        p.isFloatingPanel = true
        p.level = .popUpMenu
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
        viewModel.onCloseIndex = { [weak self] index in
            self?.onCloseIndex?(index)
        }
    }

    var isVisible: Bool {
        panel.isVisible
    }

    func updateAppLabels(_ labels: [String: AppCustomLabel]) {
        viewModel.appLabels = labels
    }

    func show(items: [WindowItem], selectedIndex: Int) {
        #if DEBUG
        let showStart = CFAbsoluteTimeGetCurrent()
        #endif
        initialMouseLocation = NSEvent.mouseLocation
        hasMouseMovedSinceShow = false
        viewModel.hoveredIndex = nil
        viewModel.isHoveringCloseButton = false
        viewModel.scrollOffsetY = 0
        viewModel.sessionRevision &+= 1
        let targetScreen = screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens.first
        applyLayout(items: items, selectedIndex: selectedIndex, on: targetScreen)
        panel.level = .popUpMenu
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
        updateHoverState(atScreenLocation: screenPoint, notifySelection: true)
    }

    #if DEBUG
    func debugSimulateMouseMove(to screenPoint: NSPoint) {
        hasMouseMovedSinceShow = true
        updateHoverState(atScreenLocation: screenPoint, notifySelection: true)
    }
    #endif

    private func updateHoverState(atScreenLocation screenPoint: NSPoint, notifySelection: Bool) {
        switch SwitcherLayout.hitTest(
            atScreenPoint: screenPoint,
            panelFrame: panel.frame,
            itemCount: viewModel.items.count,
            columns: viewModel.maxColumns,
            scrollOffsetY: viewModel.scrollOffsetY
        ) {
        case .closeButton(let index):
            viewModel.hoveredIndex = index
            viewModel.isHoveringCloseButton = true
            if notifySelection {
                onHoverIndex?(index)
            }
        case .tile(let index):
            viewModel.hoveredIndex = index
            viewModel.isHoveringCloseButton = false
            if notifySelection {
                onHoverIndex?(index)
            }
        case nil:
            viewModel.hoveredIndex = nil
            viewModel.isHoveringCloseButton = false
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
                if let hit = SwitcherLayout.hitTest(
                    atScreenPoint: screenPoint,
                    panelFrame: self.panel.frame,
                    itemCount: self.viewModel.items.count,
                    columns: self.viewModel.maxColumns,
                    scrollOffsetY: self.viewModel.scrollOffsetY
                ) {
                    if case .closeButton(let index) = hit, self.viewModel.hoveredIndex == index {
                        self.onCloseIndex?(index)
                    } else {
                        self.onClickIndex?(hit.index)
                    }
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
        if hasMouseMovedSinceShow {
            updateHoverState(atScreenLocation: NSEvent.mouseLocation, notifySelection: false)
        } else {
            viewModel.hoveredIndex = nil
            viewModel.isHoveringCloseButton = false
        }
    }

    func hide() {
        removeMouseMonitors()
        viewModel.hoveredIndex = nil
        viewModel.isHoveringCloseButton = false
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
