import AppKit
import ApplicationServices
import CoreGraphics

/// Draws only the native status items that WindowServer has positioned in a
/// usable menu-bar slot but macOS has decided not to composite. This happens
/// at the notch shoulder: the status window keeps a real frame, while
/// `kCGWindowIsOnscreen` becomes false and leaves a visible hole.
///
/// The controller never changes native order. Its small, non-activating
/// panels mirror the already captured glyph and route a click back through
/// PABar's existing native activation path.
@MainActor
final class MenuBarGlyphOverlayController {
    private struct StatusWindow {
        let frame: CGRect
        let isOnScreen: Bool
    }

    private struct ScreenGeometry {
        let screen: NSScreen
        let appKitFrame: CGRect
        let displayFrame: CGRect
        let leftSafeArea: CGRect
        let rightSafeArea: CGRect
        let xScale: CGFloat
        let yScale: CGFloat

        func appKitFrame(for windowServerFrame: CGRect) -> CGRect {
            let localX = (windowServerFrame.minX - displayFrame.minX) / xScale
            let localTop = (windowServerFrame.minY - displayFrame.minY) / yScale
            let width = windowServerFrame.width / xScale
            let height = windowServerFrame.height / yScale
            return CGRect(
                x: appKitFrame.minX + localX,
                y: appKitFrame.maxY - localTop - height,
                width: width,
                height: height
            )
        }
    }

    private struct Placement {
        let item: CapturedMenuBarItem
        let frame: CGRect
        let usesLeftNotchSpace: Bool
    }

    private struct HitTarget {
        let itemID: CGWindowID
        let visualFrame: CGRect
        let hitFrame: CGRect
    }

    private let activate: (CGWindowID) -> Void
    private var panels: [CGWindowID: MenuBarGlyphOverlayPanel] = [:]
    private var cachedPlacements: [Placement] = []
    private var cachedControlFrame: CGRect?
    private var cachedFrontmostApplicationPID: pid_t?
    private var cachedUseLeftNotchSpace = false
    private var activeHitTargets: [HitTarget] = []

    init(activate: @escaping (CGWindowID) -> Void) {
        self.activate = activate
    }

    func update(
        items: [CapturedMenuBarItem],
        controlFrame: CGRect?,
        useLeftNotchSpace: Bool,
        rememberPlacement: Bool
    ) {
        let liveIDs = Set(items.map(\.id))
        let staleIDs = panels.keys.filter { !liveIDs.contains($0) }
        for id in staleIDs {
            panels.removeValue(forKey: id)?.orderOut(nil)
        }

        guard
            let controlFrame,
            let geometry = screenGeometry(around: controlFrame),
            let windows = statusWindows(for: liveIDs)
        else {
            hide()
            return
        }

        let eligible = items.compactMap { item -> (CapturedMenuBarItem, StatusWindow)? in
            guard
                item.isMovable,
                item.image != nil,
                let window = windows[item.id],
                !window.isOnScreen,
                window.frame.width > 0,
                window.frame.height > 0,
                abs(window.frame.minY - controlFrame.minY) <= 2
            else { return nil }
            return (item, window)
        }

        var placements: [Placement] = []
        var placedIDs = Set<CGWindowID>()

        // A clipped item that already owns a complete slot in the right safe
        // area must be drawn in that exact slot. That keeps neighboring native
        // icons and popup anchoring visually aligned.
        for (item, window) in eligible where
            window.frame.minX >= geometry.rightSafeArea.minX - 0.5 &&
            window.frame.maxX <= geometry.rightSafeArea.maxX + 0.5 {
            placements.append(Placement(
                item: item,
                frame: window.frame,
                usesLeftNotchSpace: false
            ))
            placedIDs.insert(item.id)
        }

        if useLeftNotchSpace,
           let menuRightEdge = activeApplicationMenuRightEdge(
               within: geometry.leftSafeArea
           ) {
            let leadingGap: CGFloat = 10
            let notchGap: CGFloat = 7
            let minimumX = max(
                geometry.leftSafeArea.minX,
                menuRightEdge + leadingGap
            )
            let maximumX = geometry.leftSafeArea.maxX - notchGap

            // Prefer items whose genuine WindowServer slot already lies in
            // the usable left safe area. Those overlays and native popups share
            // one coordinate and need no movement at activation time.
            let exactLeftPlacements = eligible
                .filter { item, window in
                    !placedIDs.contains(item.id) &&
                        window.frame.minX >= minimumX &&
                        window.frame.maxX <= maximumX
                }
                .sorted { lhs, rhs in
                    if lhs.1.frame.minX != rhs.1.frame.minX {
                        return lhs.1.frame.minX < rhs.1.frame.minX
                    }
                    return lhs.0.id < rhs.0.id
                }

            for (item, window) in exactLeftPlacements {
                placements.append(Placement(
                    item: item,
                    frame: window.frame,
                    usesLeftNotchSpace: true
                ))
                placedIDs.insert(item.id)
            }
        }

        install(placements, geometry: geometry)
        if rememberPlacement {
            cachedPlacements = placements
            cachedControlFrame = controlFrame
            cachedFrontmostApplicationPID = NSWorkspace.shared
                .frontmostApplication?.processIdentifier
            cachedUseLeftNotchSpace = useLeftNotchSpace
        }
    }

    /// Reuses only a previously verified placement. This method is called in
    /// the same main-thread turn that changes HiddenDivider, allowing the
    /// compositor to reveal native and overlay items together. The rapid update
    /// loop that follows remains the source of truth for changed geometry.
    func showCached(
        items: [CapturedMenuBarItem],
        controlFrame: CGRect?,
        useLeftNotchSpace: Bool
    ) {
        guard
            let controlFrame,
            let cachedControlFrame,
            let geometry = screenGeometry(around: controlFrame),
            abs(controlFrame.minY - cachedControlFrame.minY) <= 1,
            abs(controlFrame.height - cachedControlFrame.height) <= 1
        else { return }

        let currentItems = Dictionary(
            items.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let currentFrontmostPID = NSWorkspace.shared
            .frontmostApplication?.processIdentifier
        let canReuseLeftPlacements = useLeftNotchSpace &&
            cachedUseLeftNotchSpace &&
            currentFrontmostPID == cachedFrontmostApplicationPID
        let horizontalShift = controlFrame.minX - cachedControlFrame.minX

        let placements = cachedPlacements.compactMap { cached -> Placement? in
            guard
                let current = currentItems[cached.item.id],
                current.stableIdentity == cached.item.stableIdentity,
                current.image != nil,
                !cached.usesLeftNotchSpace || canReuseLeftPlacements
            else { return nil }

            let frame = cached.usesLeftNotchSpace
                ? cached.frame
                : cached.frame.offsetBy(dx: horizontalShift, dy: 0)
            return Placement(
                item: current,
                frame: frame,
                usesLeftNotchSpace: cached.usesLeftNotchSpace
            )
        }
        install(placements, geometry: geometry)
    }

    func hide() {
        activeHitTargets = []
        for panel in panels.values {
            panel.orderOut(nil)
        }
    }

    private func install(
        _ placements: [Placement],
        geometry: ScreenGeometry
    ) {
        // Freeze the whole overlay group for one physical click. With
        // overlapping magnetic targets, changing any panel's order or target
        // map between mouse-down and mouse-up could otherwise reroute it.
        guard !panels.values.contains(where: \.isTrackingClick) else { return }

        let interactivePlacements = placements.map { placement in
            let visualFrame = geometry.appKitFrame(for: placement.frame)
            let safeFrame = geometry.appKitFrame(
                for: placement.usesLeftNotchSpace
                    ? geometry.leftSafeArea
                    : geometry.rightSafeArea
            )
            return (
                placement: placement,
                visualFrame: visualFrame,
                hitFrame: expandedHitFrame(
                    around: visualFrame,
                    constrainedTo: safeFrame
                )
            )
        }
        activeHitTargets = interactivePlacements.map {
            HitTarget(
                itemID: $0.placement.item.id,
                visualFrame: $0.visualFrame,
                hitFrame: $0.hitFrame
            )
        }

        let desiredIDs = Set(placements.map { $0.item.id })
        let obsoleteIDs = panels.keys.filter { !desiredIDs.contains($0) }
        for id in obsoleteIDs {
            guard panels[id]?.isTrackingClick != true else { continue }
            panels[id]?.orderOut(nil)
        }

        for interactive in interactivePlacements {
            let placement = interactive.placement
            guard let image = placement.item.image else { continue }
            let panel: MenuBarGlyphOverlayPanel
            if let existing = panels[placement.item.id] {
                panel = existing
            } else {
                panel = MenuBarGlyphOverlayPanel()
                panels[placement.item.id] = panel
            }

            // Do not disturb AppKit's mouse tracking between the physical
            // down/up pair. Also avoid needlessly re-ordering the panel every
            // 8–160 ms: repeated orderFront calls made otherwise valid clicks
            // intermittently lose their mouse-up event.
            if !panel.isTrackingClick {
                panel.update(
                    image: image,
                    imageFrame: interactive.visualFrame.offsetBy(
                        dx: -interactive.hitFrame.minX,
                        dy: -interactive.hitFrame.minY
                    ),
                    accessibilityLabel: placement.item.name,
                    action: { [weak self] point in
                        guard let self else { return }
                        if let point {
                            self.activateNearestOverlay(to: point)
                        } else {
                            self.activate(placement.item.id)
                        }
                    }
                )
                if !panel.frame.nearlyEquals(interactive.hitFrame) {
                    panel.setFrame(interactive.hitFrame, display: true)
                }
                panel.contentView?.displayIfNeeded()
                if !panel.isVisible {
                    panel.orderFrontRegardless()
                }
            }
        }
    }

    private func expandedHitFrame(
        around visualFrame: CGRect,
        constrainedTo safeFrame: CGRect
    ) -> CGRect {
        // A 44-point magnetic target is much easier to acquire than a
        // 32-point status slot. Neighboring targets may overlap; dispatch is
        // resolved to the visually nearest glyph below, so overlap cannot
        // activate the wrong item.
        let width = min(max(visualFrame.width, 44), safeFrame.width)
        var x = visualFrame.midX - width / 2
        x = max(safeFrame.minX, min(x, safeFrame.maxX - width))
        return CGRect(
            x: x,
            y: visualFrame.minY,
            width: width,
            height: visualFrame.height
        )
    }

    private func activateNearestOverlay(to point: CGPoint) {
        let matchingTargets = activeHitTargets.filter {
            $0.hitFrame.contains(point)
        }
        guard let target = matchingTargets.min(by: { lhs, rhs in
            let lhsDistance = abs(lhs.visualFrame.midX - point.x)
            let rhsDistance = abs(rhs.visualFrame.midX - point.x)
            if lhsDistance != rhsDistance {
                return lhsDistance < rhsDistance
            }
            return lhs.itemID < rhs.itemID
        }) else { return }
        activate(target.itemID)
    }

    private func statusWindows(
        for ids: Set<CGWindowID>
    ) -> [CGWindowID: StatusWindow]? {
        guard let rows = CGWindowListCopyWindowInfo(
            .optionAll,
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        var result: [CGWindowID: StatusWindow] = [:]
        for row in rows {
            guard
                let id = row[kCGWindowNumber as String] as? CGWindowID,
                ids.contains(id),
                let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds)
            else { continue }
            result[id] = StatusWindow(
                frame: frame,
                isOnScreen: (row[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            )
        }
        return result
    }

    private func screenGeometry(around frame: CGRect) -> ScreenGeometry? {
        for screen in NSScreen.screens {
            guard
                let displayID = screen.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")
                ] as? CGDirectDisplayID
            else { continue }

            let displayFrame = CGDisplayBounds(displayID)
            guard displayFrame.insetBy(dx: -2, dy: -2).contains(
                CGPoint(x: frame.midX, y: frame.midY)
            ) else { continue }
            guard
                let leftArea = screen.auxiliaryTopLeftArea,
                let rightArea = screen.auxiliaryTopRightArea
            else { return nil }

            let appKitFrame = screen.frame
            let xScale = appKitFrame.width > 0
                ? displayFrame.width / appKitFrame.width
                : 1
            let yScale = appKitFrame.height > 0
                ? displayFrame.height / appKitFrame.height
                : 1

            func windowServerArea(_ area: CGRect) -> CGRect {
                CGRect(
                    x: displayFrame.minX +
                        (area.minX - appKitFrame.minX) * xScale,
                    y: displayFrame.minY +
                        (appKitFrame.maxY - area.maxY) * yScale,
                    width: area.width * xScale,
                    height: area.height * yScale
                )
            }

            return ScreenGeometry(
                screen: screen,
                appKitFrame: appKitFrame,
                displayFrame: displayFrame,
                leftSafeArea: windowServerArea(leftArea),
                rightSafeArea: windowServerArea(rightArea),
                xScale: xScale,
                yScale: yScale
            )
        }
        return nil
    }

    private func activeApplicationMenuRightEdge(
        within leftSafeArea: CGRect
    ) -> CGFloat? {
        guard
            AXIsProcessTrusted(),
            let application = NSWorkspace.shared.frontmostApplication
        else { return nil }

        let applicationElement = AXUIElementCreateApplication(
            application.processIdentifier
        )
        var rawMenuBar: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                applicationElement,
                kAXMenuBarAttribute as CFString,
                &rawMenuBar
            ) == .success,
            let rawMenuBar,
            CFGetTypeID(rawMenuBar) == AXUIElementGetTypeID()
        else { return nil }

        let menuBar = unsafeDowncast(rawMenuBar, to: AXUIElement.self)
        var rawChildren: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                menuBar,
                kAXChildrenAttribute as CFString,
                &rawChildren
            ) == .success,
            let children = rawChildren as? NSArray
        else { return nil }

        var rightEdge = leftSafeArea.minX
        for value in children {
            let object = value as AnyObject
            guard
                CFGetTypeID(object) == AXUIElementGetTypeID(),
                let frame = accessibilityFrame(
                    of: unsafeDowncast(object, to: AXUIElement.self)
                ),
                frame.minX < leftSafeArea.maxX,
                frame.maxX > leftSafeArea.minX,
                frame.minY <= leftSafeArea.maxY + 2,
                frame.maxY >= leftSafeArea.minY - 2
            else { continue }
            rightEdge = max(rightEdge, min(frame.maxX, leftSafeArea.maxX))
        }
        return rightEdge
    }

    private func accessibilityFrame(of element: AXUIElement) -> CGRect? {
        var rawPosition: CFTypeRef?
        var rawSize: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element,
                kAXPositionAttribute as CFString,
                &rawPosition
            ) == .success,
            AXUIElementCopyAttributeValue(
                element,
                kAXSizeAttribute as CFString,
                &rawSize
            ) == .success,
            let rawPosition,
            let rawSize,
            CFGetTypeID(rawPosition) == AXValueGetTypeID(),
            CFGetTypeID(rawSize) == AXValueGetTypeID()
        else { return nil }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard
            AXValueGetValue(
                unsafeDowncast(rawPosition, to: AXValue.self),
                .cgPoint,
                &position
            ),
            AXValueGetValue(
                unsafeDowncast(rawSize, to: AXValue.self),
                .cgSize,
                &size
            ),
            position.x.isFinite,
            position.y.isFinite,
            size.width > 0,
            size.height > 0
        else { return nil }
        return CGRect(origin: position, size: size)
    }
}

private final class MenuBarGlyphOverlayPanel: NSPanel {
    private let itemView = MenuBarGlyphOverlayItemView()

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        worksWhenModal = true
        becomesKeyOnlyIfNeeded = true
        level = NSWindow.Level(
            rawValue: NSWindow.Level.statusBar.rawValue + 1
        )
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        contentView = itemView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var isTrackingClick: Bool { itemView.isTrackingClick }

    func update(
        image: NSImage,
        imageFrame: CGRect,
        accessibilityLabel: String,
        action: @escaping (CGPoint?) -> Void
    ) {
        itemView.update(
            image: image,
            imageFrame: imageFrame,
            accessibilityLabel: accessibilityLabel,
            action: action
        )
    }
}

private final class MenuBarGlyphOverlayItemView: NSView {
    private let imageView = NSImageView()
    private var sourceImage: NSImage?
    private var imageFrame = CGRect.zero
    private var actionHandler: (CGPoint?) -> Void = { _ in }
    private(set) var isTrackingClick = false
    private var clickStartScreenPoint: CGPoint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        imageView.imageAlignment = .alignCenter
        imageView.imageScaling = .scaleProportionallyDown
        imageView.autoresizingMask = [.width, .height]
        imageView.frame = bounds
        imageView.setAccessibilityElement(false)
        addSubview(imageView)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        imageView.frame = imageFrame
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0, bounds.contains(point) else {
            return nil
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        isTrackingClick = true
        clickStartScreenPoint = window?.convertPoint(
            toScreen: event.locationInWindow
        )
    }

    override func mouseUp(with event: NSEvent) {
        let wasTracking = isTrackingClick
        isTrackingClick = false
        let startPoint = clickStartScreenPoint
        clickStartScreenPoint = nil
        guard wasTracking, let startPoint else { return }
        actionHandler(startPoint)
    }

    override func accessibilityPerformPress() -> Bool {
        actionHandler(nil)
        return true
    }

    func update(
        image: NSImage,
        imageFrame: CGRect,
        accessibilityLabel: String,
        action: @escaping (CGPoint?) -> Void
    ) {
        self.imageFrame = imageFrame
        imageView.frame = imageFrame
        if sourceImage !== image {
            sourceImage = image
            imageView.image = Self.retinaPreparedImage(image)
        }
        imageView.contentTintColor = image.isTemplate ? .labelColor : nil
        toolTip = accessibilityLabel
        setAccessibilityLabel(accessibilityLabel)
        actionHandler = action
    }

    private static func retinaPreparedImage(_ image: NSImage) -> NSImage {
        let logicalSize = image.size
        guard logicalSize.width > 0, logicalSize.height > 0 else { return image }
        let requiredWidth = Int(ceil(logicalSize.width * 1.75))
        let requiredHeight = Int(ceil(logicalSize.height * 1.75))
        if image.representations.contains(where: {
            $0.pixelsWide >= requiredWidth && $0.pixelsHigh >= requiredHeight
        }) {
            return image
        }

        // Older cached captures may contain only a 1× representation. AppKit
        // otherwise smooths that bitmap while scaling it to a Retina panel,
        // making monochrome status glyphs look visibly soft. Promote it to a
        // 2× backing representation with pixel-aligned sampling; future safe-
        // slot captures replace it with genuine 2× pixels automatically.
        let pixelWidth = max(Int(ceil(logicalSize.width * 2)), 2)
        let pixelHeight = max(Int(ceil(logicalSize.height * 2)), 2)
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bitmapFormat: [],
                bytesPerRow: 0,
                bitsPerPixel: 0
            ),
            let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return image }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .none
        image.draw(
            in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight),
            from: CGRect(origin: .zero, size: logicalSize),
            operation: .copy,
            fraction: 1
        )
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        bitmap.size = logicalSize
        let prepared = NSImage(size: logicalSize)
        prepared.addRepresentation(bitmap)
        prepared.isTemplate = image.isTemplate
        return prepared
    }
}

private extension CGRect {
    func nearlyEquals(_ other: CGRect, tolerance: CGFloat = 0.25) -> Bool {
        abs(minX - other.minX) <= tolerance &&
            abs(minY - other.minY) <= tolerance &&
            abs(width - other.width) <= tolerance &&
            abs(height - other.height) <= tolerance
    }
}
