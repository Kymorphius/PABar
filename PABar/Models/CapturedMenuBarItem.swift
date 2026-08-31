import AppKit
import CoreGraphics

enum CapturedMenuBarItemCapability: Equatable {
    case movable
    case fixedBySystem(message: String)

    var isMovable: Bool {
        if case .movable = self { return true }
        return false
    }

    var fixedMessage: String? {
        guard case let .fixedBySystem(message) = self else { return nil }
        return message
    }
}

struct CapturedMenuBarItem: Identifiable {
    static let fixedWindowNames: Set<String> = ["Clock", "BentoBox-0"]

    let id: CGWindowID
    var stableIdentity: String
    var name: String
    let windowName: String
    let ownerName: String
    let ownerBundleIdentifier: String
    let ownerPID: pid_t
    let originalFrame: CGRect
    let image: NSImage?
    var isCollected: Bool

    /// Clock and Control Center are owned by macOS and cannot be moved across
    /// PABar's divider with the same native status-item operation as other
    /// menu-bar items.
    var capability: CapturedMenuBarItemCapability {
        switch windowName {
        case "Clock":
            return .fixedBySystem(message: "时钟由 macOS 固定，无法收纳")
        case "BentoBox-0":
            return .fixedBySystem(message: "控制中心由 macOS 固定，无法收纳")
        default:
            return .movable
        }
    }

    var isMovable: Bool { capability.isMovable }
}
