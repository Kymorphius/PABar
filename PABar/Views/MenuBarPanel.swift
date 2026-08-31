import AppKit
import SwiftUI

struct MenuBarPanel: View {
    @ObservedObject var store: MenuBarStore
    let openSettings: () -> Void
    let toggleCollection: () -> Void
    let refreshSystemItems: () async -> Void
    let pinSystemItem: (CGWindowID) -> Void
    let collectSystemItem: (CGWindowID) -> Void
    let moveSystemItemToLayout: (CGWindowID, MenuBarLayoutZone, Int?) -> Void
    let reorderSystemItem: (CGWindowID, CGWindowID, Bool) -> Void
    let activateSystemItem: (CGWindowID) -> Void

    @FocusState private var searchFocused: Bool
    @State private var fixedItemToast: String?
    @State private var fixedItemToastToken = UUID()

    private static let systemItemCardWidth: CGFloat = 61.6
    private static let systemItemCardHeight: CGFloat = 58
    private static let systemItemGridSpacing: CGFloat = 8
    private static let systemItemGridColumns = Array(
        repeating: GridItem(
            .fixed(systemItemCardWidth),
            spacing: systemItemGridSpacing,
            alignment: .top
        ),
        count: 5
    )

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)

            ScrollView {
                VStack(spacing: 14) {
                    collectedSystemBar

                    if !store.searchText.isEmpty {
                        searchResults
                    }
                }
                .padding(16)
            }

            Divider().opacity(0.6)
            footer
        }
        .frame(width: 388, height: 590)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            if let fixedItemToast {
                Text(fixedItemToast)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                    .padding(.bottom, 54)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .onExitCommand {
            if !store.searchText.isEmpty {
                store.searchText = ""
            }
        }
    }

    private var collectedSystemBar: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("已收纳的菜单栏")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if store.isCapturingSystemItems {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await refreshSystemItems() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("刷新图标")
                }
            }

            if !store.screenCapturePermissionGranted {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.dashed.badge.record")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("需要屏幕录制权限")
                            .font(.system(size: 12, weight: .semibold))
                        Text("授权后才能在第二栏显示真实图标")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("授权") {
                        Task { await refreshSystemItems() }
                    }
                    .controlSize(.small)
                }
                .padding(11)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            } else if !store.accessibilityPermissionGranted {
                HStack(spacing: 10) {
                    Image(systemName: "hand.point.up.left.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("需要辅助功能权限")
                            .font(.system(size: 12, weight: .semibold))
                        Text("授权后才能显示、收纳和点击菜单栏项目")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("授权") {
                        Task { await refreshSystemItems() }
                    }
                    .controlSize(.small)
                }
                .padding(11)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            } else if store.capturedSystemItems.isEmpty {
                Text("没有检测到菜单栏项目")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            } else {
                capturedSystemItemWell(
                    items: store.ordinaryCapturedItems,
                    hint: "左键显示 / 收纳，拖动同步调整顺序"
                )

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("已隐藏的项目")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text("右键移回收纳")
                    }
                    .foregroundStyle(.secondary)

                    if store.hiddenCapturedItems.isEmpty {
                        Text("暂无隐藏项目")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        capturedSystemItemWell(
                            items: store.hiddenCapturedItems,
                            hint: "隐藏项目仍可通过搜索找到"
                        )
                    }
                }
            }
        }
    }

    private func capturedSystemItemWell(
        items: [CapturedMenuBarItem],
        hint: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("亮色常驻，暗色收纳", systemImage: "circle.lefthalf.filled")
                Spacer()
                Text(hint)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.tertiary)

            if items.isEmpty {
                Text("没有检测到菜单栏项目")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            } else {
                LazyVGrid(
                    columns: Self.systemItemGridColumns,
                    spacing: Self.systemItemGridSpacing
                ) {
                    ForEach(items) { item in
                        systemItemButton(item)
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.38), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func systemItemButton(_ item: CapturedMenuBarItem) -> some View {
        CapturedMenuBarMouseTarget(
            content: AnyView(
                ZStack {
                    if item.windowName == "Clock" {
                        Image(systemName: "clock")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else if let image = item.image {
                        Image(nsImage: image)
                            .renderingMode(image.isTemplate ? .template : .original)
                            .foregroundStyle(item.isCollected ? Color.secondary : Color.accentColor)
                    } else {
                        Image(systemName: "circle.grid.2x2.fill")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 29, maxHeight: 29)
                .clipped()
                .overlay(alignment: .bottom) {
                    Text(item.name)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .offset(y: 14)
                }
                .frame(height: 50, alignment: .top)
                .padding(.top, 8)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if !item.isMovable {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(4)
                            .background(.thinMaterial, in: Circle())
                            .offset(x: -2, y: 1)
                    }
                }
                .background(
                    item.isCollected
                        ? Color.primary.opacity(0.055)
                        : Color.accentColor.opacity(0.20),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            ),
            onLeftClick: {
                guard item.isMovable else {
                    showFixedItemToast(for: item)
                    return
                }
                if item.isCollected {
                    pinSystemItem(item.id)
                } else {
                    collectSystemItem(item.id)
                }
            },
            onRightClick: {
                guard item.isMovable else {
                    showFixedItemToast(for: item)
                    return
                }
                switch store.layoutZone(for: item) {
                case .collected:
                    moveSystemItemToLayout(item.id, .hidden, nil)
                case .hidden:
                    moveSystemItemToLayout(item.id, .collected, nil)
                case .visible:
                    break
                }
            },
            dragPayload: item.isMovable ? String(item.id) : nil,
            onDrop: { rawID, insertAfter in
                guard
                    let sourceID = UInt32(rawID),
                    sourceID != item.id,
                    let source = store.capturedSystemItems.first(where: { $0.id == sourceID }),
                    source.isMovable,
                    store.layoutZone(for: source) == store.layoutZone(for: item)
                else { return false }

                reorderSystemItem(sourceID, item.id, insertAfter)
                return true
            }
        )
        .frame(
            width: Self.systemItemCardWidth,
            height: Self.systemItemCardHeight
        )
        .clipped()
        .buttonStyle(IOSMenuItemButtonStyle(isPinned: !item.isCollected))
        .help(item.capability.fixedMessage ?? item.name)
    }

    private func showFixedItemToast(for item: CapturedMenuBarItem) {
        guard let message = item.capability.fixedMessage else { return }
        let token = UUID()
        fixedItemToastToken = token
        withAnimation(.easeOut(duration: 0.16)) {
            fixedItemToast = message
        }

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard fixedItemToastToken == token else { return }
            withAnimation(.easeIn(duration: 0.18)) {
                fixedItemToast = nil
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.gradient)
                Image(systemName: "rectangle.3.group.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text("PABar")
                    .font(.system(size: 14, weight: .semibold))
                Text(store.isExpanded ? "全部项目" : "常驻项目")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索", text: $store.searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                if !store.searchText.isEmpty {
                    Button {
                        store.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 9)
            .frame(width: 155, height: 30)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))

            Button(action: toggleCollection) {
                Image(systemName: store.systemItemsCollapsed ? "arrow.right.and.line.vertical.and.arrow.left" : "arrow.left.and.line.vertical.and.arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .background(store.systemItemsCollapsed ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .help(store.systemItemsCollapsed ? "展开系统菜单栏项目" : "收纳系统菜单栏项目")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var searchResults: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("搜索结果")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            let results = CapturedMenuBarSearch.rankedItems(
                store.capturedSystemItems,
                query: store.searchText
            )
            if results.isEmpty {
                ContentUnavailableView("没有匹配项目", systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, minHeight: 250)
            } else {
                ForEach(results) { item in
                    CapturedMenuBarSearchRow(item: item) {
                        activateSystemItem(item.id)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Button(action: openSettings) {
                Label("偏好设置", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.plain)

            Spacer()

            Text(store.systemItemsCollapsed ? "已收纳 · ⌃⌘B 展开" : "已展开 · ⌃⌘B 收纳")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

}

private struct IOSMenuItemButtonStyle: ButtonStyle {
    let isPinned: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity)
            .background(
                configuration.isPressed
                    ? Color.accentColor.opacity(0.22)
                    : (isPinned ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.055)),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// SwiftUI's context menu gesture necessarily presents an NSMenu. PABar's
/// collected/hidden toggle is intentionally a direct right-click instead, so
/// this small AppKit bridge handles the two mouse buttons without letting a
/// right click fall through to the left-click action.
private struct CapturedMenuBarMouseTarget: NSViewRepresentable {
    let content: AnyView
    let onLeftClick: () -> Void
    let onRightClick: () -> Void
    let dragPayload: String?
    let onDrop: (String, Bool) -> Bool

    func makeNSView(context: Context) -> MouseTargetView {
        MouseTargetView(
            content: content,
            onLeftClick: onLeftClick,
            onRightClick: onRightClick,
            dragPayload: dragPayload,
            onDrop: onDrop
        )
    }

    func updateNSView(_ nsView: MouseTargetView, context: Context) {
        nsView.update(
            content: content,
            onLeftClick: onLeftClick,
            onRightClick: onRightClick,
            dragPayload: dragPayload,
            onDrop: onDrop
        )
    }

    final class MouseTargetView: NSView {
        private let hostingView: NSHostingView<AnyView>
        private var leftAction: () -> Void
        private var rightAction: () -> Void
        private var payload: String?
        private var dropAction: (String, Bool) -> Bool
        private var mouseDownPoint: NSPoint?
        private var beganDragging = false

        init(
            content: AnyView,
            onLeftClick: @escaping () -> Void,
            onRightClick: @escaping () -> Void,
            dragPayload: String?,
            onDrop: @escaping (String, Bool) -> Bool
        ) {
            hostingView = NSHostingView(rootView: content)
            leftAction = onLeftClick
            rightAction = onRightClick
            payload = dragPayload
            dropAction = onDrop
            super.init(frame: .zero)
            addSubview(hostingView)
            registerForDraggedTypes([.string])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func update(
            content: AnyView,
            onLeftClick: @escaping () -> Void,
            onRightClick: @escaping () -> Void,
            dragPayload: String?,
            onDrop: @escaping (String, Bool) -> Bool
        ) {
            hostingView.rootView = content
            leftAction = onLeftClick
            rightAction = onRightClick
            payload = dragPayload
            dropAction = onDrop
            invalidateIntrinsicContentSize()
        }

        override var intrinsicContentSize: NSSize {
            NSSize(
                width: NSView.noIntrinsicMetric,
                height: hostingView.fittingSize.height
            )
        }

        override func layout() {
            super.layout()
            hostingView.frame = bounds
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(point) ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownPoint = convert(event.locationInWindow, from: nil)
            beganDragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard
                !beganDragging,
                let payload,
                let mouseDownPoint
            else { return }

            let point = convert(event.locationInWindow, from: nil)
            guard hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) >= 4 else {
                return
            }

            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(payload, forType: .string)
            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
            draggingItem.setDraggingFrame(bounds, contents: dragImage())
            beganDragging = true
            beginDraggingSession(with: [draggingItem], event: event, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            defer {
                mouseDownPoint = nil
                beganDragging = false
            }
            guard !beganDragging else { return }
            leftAction()
        }

        override func rightMouseDown(with event: NSEvent) {
            rightAction()
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            accepts(sender) ? .move : []
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            accepts(sender) ? .move : []
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard
                let rawID = sender.draggingPasteboard.string(forType: .string)
            else { return false }
            let point = convert(sender.draggingLocation, from: nil)
            return dropAction(rawID, point.x >= bounds.midX)
        }

        private func accepts(_ sender: NSDraggingInfo) -> Bool {
            guard
                payload != nil,
                let rawID = sender.draggingPasteboard.string(forType: .string)
            else { return false }
            return rawID != payload
        }

        private func dragImage() -> NSImage {
            guard let representation = bitmapImageRepForCachingDisplay(in: bounds) else {
                return NSImage(size: bounds.size)
            }
            cacheDisplay(in: bounds, to: representation)
            let image = NSImage(size: bounds.size)
            image.addRepresentation(representation)
            return image
        }
    }
}

extension CapturedMenuBarMouseTarget.MouseTargetView: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .move
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }
}

private struct ItemSection: View {
    let title: String
    let subtitle: String
    let items: [MenuBarItem]
    let destination: ItemVisibility
    @ObservedObject var store: MenuBarStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .foregroundStyle(.secondary)

            if items.isEmpty {
                Text("拖到这里")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            } else {
                VStack(spacing: 2) {
                    ForEach(items) { item in
                        ItemRow(item: item, store: store)
                            .draggable(item.id.uuidString)
                    }
                }
                .padding(5)
                .background(.background.opacity(0.48), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .dropDestination(for: String.self) { values, _ in
            guard let value = values.first, let id = UUID(uuidString: value) else { return false }
            withAnimation(.snappy) { store.move(id, to: destination) }
            return true
        }
    }
}

private struct ItemRow: View {
    let item: MenuBarItem
    @ObservedObject var store: MenuBarStore

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: item.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(hex: item.tintHex))
                .frame(width: 32, height: 32)
                .background(Color(hex: item.tintHex).opacity(0.13), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 13, weight: .medium))
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { item.isEnabled },
                set: { _ in store.toggleEnabled(item.id) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.mini)

            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 8)
        .frame(height: 48)
        .contentShape(Rectangle())
        .contextMenu { ItemMenu(item: item, store: store) }
    }
}

private struct ItemMenu: View {
    let item: MenuBarItem
    @ObservedObject var store: MenuBarStore

    var body: some View {
        ForEach(ItemVisibility.allCases) { visibility in
            Button {
                store.move(item.id, to: visibility)
            } label: {
                Label(visibility.title, systemImage: visibility.symbol)
            }
            .disabled(item.visibility == visibility)
        }
    }
}
