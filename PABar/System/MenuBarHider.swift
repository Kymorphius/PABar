import AppKit
import CoreGraphics
import Foundation
import ObjectiveC.runtime

// MARK: - Undocumented SkyLight symbols

// These symbols are exported by macOS but are not part of the public SDK.
// Keep them isolated here so the app can fail closed if Apple changes them.
private typealias CGSConnectionID = Int32

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSGetOnScreenWindowCount")
private func CGSGetOnScreenWindowCount(
    _ connection: CGSConnectionID,
    _ targetConnection: CGSConnectionID,
    _ count: UnsafeMutablePointer<Int32>
) -> CGError

/// AppKit normally adds 8 points of padding to each side of a status item,
/// even when the item has no image or title. Bartender's separator bypasses
/// that padding so its revealed window is genuinely one point wide.
///
/// `NSSceneStatusItem` inherits this private method from `NSStatusItem` on the
/// target macOS release. Add a process-local override and preserve AppKit's
/// original behavior for every status item except PABar's hidden divider.
@MainActor
private enum CompactStatusItemLayout {
    private static var isInstalled = false

    static func install(for autosaveNames: Set<String>) -> Bool {
        if isInstalled { return true }

        let selector = NSSelectorFromString("_viewFillsWindow")
        guard
            let statusItemClass = NSClassFromString("NSSceneStatusItem"),
            let inheritedMethod = class_getInstanceMethod(statusItemClass, selector),
            let typeEncoding = method_getTypeEncoding(inheritedMethod)
        else {
            return false
        }

        typealias OriginalFunction = @convention(c) (AnyObject, Selector) -> Bool
        let originalFunction = unsafeBitCast(
            method_getImplementation(inheritedMethod),
            to: OriginalFunction.self
        )
        let replacementBlock: @convention(block) (AnyObject) -> Bool = { object in
            guard
                let statusItem = object as? NSStatusItem,
                let autosaveName = statusItem.autosaveName,
                autosaveNames.contains(autosaveName)
            else {
                return originalFunction(object, selector)
            }
            return true
        }
        let replacement = imp_implementationWithBlock(replacementBlock)

        guard class_addMethod(statusItemClass, selector, replacement, typeEncoding) else {
            imp_removeBlock(replacement)
            return false
        }

        isInstalled = true
        return true
    }
}

@MainActor
final class MenuBarHider {
    private enum Constants {
        static let controlAutosaveName = "PABar.Control"
        static let dividerAutosaveName = "PABar.HiddenDivider"
        static let alwaysHiddenDividerAutosaveName = "PABar.AlwaysHiddenDivider"
        static let legacyAlignmentAutosaveName = "PABar.AlignmentGap"
        static let expandedLength: CGFloat = 10_000
        static let revealedLength: CGFloat = 1
    }

    private(set) var dividerItem: NSStatusItem?
    private(set) var alwaysHiddenDividerItem: NSStatusItem?
    private var controlItem: NSStatusItem?
    private(set) var isCollapsed = false
    private(set) var areHiddenItemsRevealed = false

    /// Installs the hidden section divider immediately to the left of PABar's control item.
    /// The preferred-position defaults are undocumented AppKit behavior.
    func installDivider() {
        guard dividerItem == nil else { return }

        seedPreferredPositionIfNeeded(0, autosaveName: Constants.controlAutosaveName)
        seedPreferredPositionIfNeeded(1, autosaveName: Constants.dividerAutosaveName)
        _ = CompactStatusItemLayout.install(for: [
            Constants.dividerAutosaveName,
            Constants.alwaysHiddenDividerAutosaveName
        ])

        // Older builds kept a second invisible alignment item beside the
        // divider. It is unnecessary for native reveal and visibly reserved
        // another 16–17 points, so make its persisted visibility explicit.
        UserDefaults.standard.set(
            false,
            forKey: "NSStatusItem Visible \(Constants.legacyAlignmentAutosaveName)"
        )
        UserDefaults.standard.set(
            false,
            forKey: "NSStatusItem VisibleCC \(Constants.legacyAlignmentAutosaveName)"
        )

        let item = NSStatusBar.system.statusItem(withLength: 0)
        item.autosaveName = Constants.dividerAutosaveName
        UserDefaults.standard.set(true, forKey: "NSStatusItem Visible \(Constants.dividerAutosaveName)")
        item.isVisible = true
        item.button?.image = nil
        item.button?.title = ""
        item.button?.toolTip = "PABar 收纳分隔线"
        item.length = Constants.revealedLength
        dividerItem = item

        seedAlwaysHiddenDividerPosition()
        let alwaysHiddenItem = NSStatusBar.system.statusItem(withLength: 0)
        alwaysHiddenItem.autosaveName = Constants.alwaysHiddenDividerAutosaveName
        UserDefaults.standard.set(
            true,
            forKey: "NSStatusItem Visible \(Constants.alwaysHiddenDividerAutosaveName)"
        )
        alwaysHiddenItem.isVisible = true
        alwaysHiddenItem.button?.image = nil
        alwaysHiddenItem.button?.title = ""
        alwaysHiddenItem.button?.toolTip = "PABar 永久隐藏分隔线"
        alwaysHiddenItem.length = Constants.expandedLength
        alwaysHiddenDividerItem = alwaysHiddenItem
        areHiddenItemsRevealed = false
    }

    func configureControlItem(_ item: NSStatusItem) {
        seedPreferredPositionIfNeeded(0, autosaveName: Constants.controlAutosaveName)
        item.autosaveName = Constants.controlAutosaveName
        UserDefaults.standard.set(true, forKey: "NSStatusItem Visible \(Constants.controlAutosaveName)")
        item.isVisible = true
        controlItem = item
    }

    var controlFrame: CGRect? {
        windowServerFrame(named: Constants.controlAutosaveName)
    }

    var dividerFrame: CGRect? {
        windowServerFrame(named: Constants.dividerAutosaveName)
    }

    var alwaysHiddenDividerFrame: CGRect? {
        windowServerFrame(named: Constants.alwaysHiddenDividerAutosaveName)
    }

    /// The oversized divider extends far beyond the visible display. Limit
    /// hover activation to the divider's visible, notch-safe menu-bar slice.
    var hoverMaskFrame: CGRect? {
        guard let dividerFrame else { return nil }
        guard let safeArea = menuBarSafeArea(around: controlFrame ?? dividerFrame) else {
            return dividerFrame
        }

        let visibleFrame = dividerFrame.intersection(safeArea)
        guard !visibleFrame.isNull,
              visibleFrame.width > 0,
              visibleFrame.height > 0 else { return nil }
        return visibleFrame
    }

    /// WindowServer and CGEvent both use the top-left global coordinate
    /// system. Keep this test in that space; NSEvent.mouseLocation is not
    /// interchangeable here because it uses AppKit's bottom-left origin.
    func isPointerInMenuBar(_ point: CGPoint?) -> Bool {
        guard let point, let controlFrame else { return false }
        let tolerance: CGFloat = 6
        return point.y >= controlFrame.minY - tolerance &&
            point.y <= controlFrame.maxY + tolerance
    }

    func pinDestination(for itemWidth: CGFloat) -> CGPoint? {
        guard
            windowServerFrame(named: Constants.dividerAutosaveName) != nil,
            let currentControlFrame = controlFrame
        else {
            return nil
        }
        // The move service treats this as the item's center. Target the gap
        // immediately before PABar.Control so the native order remains
        // divider → resident items → control. The item must be centered one
        // half-width to the left of the control's live left edge; adding the
        // half-width would place the drop point inside the control region.
        let targetLeft = currentControlFrame.minX
        return CGPoint(
            x: targetLeft - itemWidth / 2,
            y: currentControlFrame.midY
        )
    }

    var collectionDestination: CGPoint? {
        collectionDestination(for: 48)
    }

    func collectionDestination(for itemWidth: CGFloat) -> CGPoint? {
        guard let dividerFrame = windowServerFrame(named: Constants.dividerAutosaveName) else {
            return nil
        }
        return CGPoint(
            x: dividerFrame.minX - max(itemWidth, 1) / 2,
            y: dividerFrame.midY
        )
    }

    func alwaysHiddenDestination(for itemWidth: CGFloat) -> CGPoint? {
        guard let dividerFrame = windowServerFrame(
            named: Constants.alwaysHiddenDividerAutosaveName
        ) else {
            return nil
        }
        return CGPoint(
            x: dividerFrame.minX - max(itemWidth, 1) / 2,
            y: dividerFrame.midY
        )
    }

    func isOnVisibleSide(_ frame: CGRect) -> Bool {
        guard let dividerFrame = windowServerFrame(named: Constants.dividerAutosaveName) else {
            return false
        }
        return frame.midX > dividerFrame.maxX
    }

    func isOnCollectedSide(_ frame: CGRect) -> Bool {
        guard let dividerFrame = windowServerFrame(named: Constants.dividerAutosaveName) else {
            return false
        }
        return frame.midX < dividerFrame.minX
    }

    func isInCollectedZone(_ frame: CGRect) -> Bool {
        guard
            let dividerFrame = windowServerFrame(named: Constants.dividerAutosaveName),
            let alwaysHiddenDividerFrame = windowServerFrame(
                named: Constants.alwaysHiddenDividerAutosaveName
            )
        else {
            return false
        }
        return frame.midX > alwaysHiddenDividerFrame.maxX &&
            frame.midX < dividerFrame.minX
    }

    func isInAlwaysHiddenZone(_ frame: CGRect) -> Bool {
        guard let dividerFrame = windowServerFrame(
            named: Constants.alwaysHiddenDividerAutosaveName
        ) else {
            return false
        }
        return frame.midX < dividerFrame.minX
    }

    /// Returns the right-side menu-bar area that is actually available to
    /// status items. On notched displays AppKit exposes the notch-safe region
    /// as `auxiliaryTopRightArea`; on other displays the whole top strip is
    /// available. The result is expressed in WindowServer's top-left space.
    func residentSafeArea(before controlFrame: CGRect? = nil) -> CGRect? {
        guard let controlFrame else {
            return menuBarSafeArea(around: self.controlFrame)
        }
        return menuBarSafeArea(around: controlFrame)
    }

    /// Tests only the notch-safe menu-bar bounds. It intentionally does not
    /// require the item to be before PABar.Control, so fixed items and native
    /// items that live to the control's right remain bright and activatable.
    func isMenuBarFrameSafe(_ frame: CGRect) -> Bool {
        guard let safeArea = menuBarSafeArea(around: frame) else { return false }
        let tolerance: CGFloat = 2
        return frame.minX >= safeArea.minX - tolerance &&
            frame.maxX <= safeArea.maxX + tolerance &&
            frame.minY >= safeArea.minY - tolerance &&
            frame.maxY <= safeArea.maxY + tolerance
    }

    func isResidentFrameSafe(
        _ frame: CGRect,
        before controlFrame: CGRect? = nil
    ) -> Bool {
        guard
            frame.width > 0,
            frame.height > 0,
            frame.minX.isFinite,
            frame.maxX.isFinite,
            frame.minY.isFinite,
            frame.maxY.isFinite,
            let controlFrame = controlFrame ?? self.controlFrame,
            isMenuBarFrameSafe(frame)
        else {
            return false
        }

        let tolerance: CGFloat = 2
        return
            frame.maxX <= controlFrame.minX + tolerance
    }

    private func menuBarSafeArea(around frame: CGRect?) -> CGRect? {
        let screenGeometries = NSScreen.screens.compactMap { screen -> (NSScreen, CGRect)? in
            guard let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID else {
                return (screen, screen.frame)
            }
            return (screen, CGDisplayBounds(displayID))
        }
        guard !screenGeometries.isEmpty else { return nil }

        var selected = screenGeometries[0]
        if let frame {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            var matchedGeometry: (NSScreen, CGRect)?
            for geometry in screenGeometries {
                if geometry.1.insetBy(dx: -2, dy: -2).contains(center) {
                    matchedGeometry = geometry
                    break
                }
            }
            if let matchedGeometry {
                selected = matchedGeometry
            } else {
                for geometry in screenGeometries where geometry.1.intersects(frame) {
                    selected = geometry
                    break
                }
            }
        } else if let mainScreen = NSScreen.main {
            for geometry in screenGeometries where geometry.0 === mainScreen {
                selected = geometry
                break
            }
        }

        let screen = selected.0
        let windowServerFrame = selected.1
        let appFrame = screen.frame
        let xScale = appFrame.width > 0 ? windowServerFrame.width / appFrame.width : 1
        let yScale = appFrame.height > 0 ? windowServerFrame.height / appFrame.height : 1

        if let rightArea = screen.auxiliaryTopRightArea {
            let localMinX = (rightArea.minX - appFrame.minX) * xScale
            let localMaxY = (rightArea.maxY - appFrame.minY) * yScale
            let height = rightArea.height * yScale
            return CGRect(
                x: windowServerFrame.minX + localMinX,
                y: windowServerFrame.minY + windowServerFrame.height - localMaxY,
                width: rightArea.width * xScale,
                height: height
            )
        }

        return CGRect(
            x: windowServerFrame.minX,
            y: windowServerFrame.minY,
            width: windowServerFrame.width,
            height: min(29 * yScale, windowServerFrame.height)
        )
    }

    private func windowServerFrame(named windowName: String) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        let candidates = list.compactMap { info -> (frame: CGRect, isOnScreen: Bool)? in
            guard
                (info[kCGWindowName as String] as? String) == windowName,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds),
                frame.width > 0,
                frame.height > 0,
                frame.minX.isFinite,
                frame.maxX.isFinite,
                frame.minY.isFinite,
                frame.maxY.isFinite
            else {
                return nil
            }

            return (
                frame: frame,
                isOnScreen: (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            )
        }

        return candidates
            .sorted { lhs, rhs in
                if lhs.isOnScreen != rhs.isOnScreen {
                    return lhs.isOnScreen
                }
                return false
            }
            .first?.frame
    }

    /// Uses the oversized-divider technique employed by menu bar managers.
    /// Items positioned to the left of this divider are pushed outside the available menu bar area.
    @discardableResult
    func setCollapsed(_ collapsed: Bool) -> Bool {
        guard privateWindowServerIsAvailable(), let dividerItem else {
            isCollapsed = false
            return false
        }

        dividerItem.length = collapsed ? Constants.expandedLength : Constants.revealedLength
        isCollapsed = collapsed
        return true
    }

    func toggle() -> Bool {
        setCollapsed(!isCollapsed)
    }

    @discardableResult
    func setHiddenItemsRevealed(_ revealed: Bool) -> Bool {
        guard privateWindowServerIsAvailable(), let alwaysHiddenDividerItem else {
            areHiddenItemsRevealed = true
            return false
        }

        alwaysHiddenDividerItem.length = revealed
            ? Constants.revealedLength
            : Constants.expandedLength
        areHiddenItemsRevealed = revealed
        return true
    }

    func restoreAndRemove() {
        if let dividerItem {
            dividerItem.length = Constants.revealedLength
            NSStatusBar.system.removeStatusItem(dividerItem)
        }
        if let alwaysHiddenDividerItem {
            alwaysHiddenDividerItem.length = Constants.revealedLength
            NSStatusBar.system.removeStatusItem(alwaysHiddenDividerItem)
        }
        self.dividerItem = nil
        self.alwaysHiddenDividerItem = nil
        isCollapsed = false
        areHiddenItemsRevealed = true
    }

    /// Calls an undocumented WindowServer function as a compatibility probe.
    /// A failure disables collection instead of leaving a giant status item installed.
    private func privateWindowServerIsAvailable() -> Bool {
        var count: Int32 = 0
        let connection = CGSMainConnectionID()
        return CGSGetOnScreenWindowCount(connection, 0, &count) == .success && count > 0
    }

    private func seedPreferredPositionIfNeeded(_ position: CGFloat, autosaveName: String) {
        let key = "NSStatusItem Preferred Position \(autosaveName)"
        guard UserDefaults.standard.object(forKey: key) == nil else { return }
        UserDefaults.standard.set(position, forKey: key)
    }

    /// AppKit continuously rewrites status-item preferred positions as native
    /// items launch and terminate. Anchor the permanent divider immediately to
    /// the left of the live collection divider instead of relying on a fixed
    /// numeric position, which can place it to the right of PABar.Control on
    /// an existing installation.
    private func seedAlwaysHiddenDividerPosition() {
        let defaults = UserDefaults.standard
        let dividerKey = "NSStatusItem Preferred Position \(Constants.dividerAutosaveName)"
        let alwaysHiddenKey =
            "NSStatusItem Preferred Position \(Constants.alwaysHiddenDividerAutosaveName)"
        let dividerPosition = (defaults.object(forKey: dividerKey) as? NSNumber)?.doubleValue ?? 1
        defaults.set(dividerPosition + 1, forKey: alwaysHiddenKey)
    }
}
