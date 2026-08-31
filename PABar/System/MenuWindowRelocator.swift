import AppKit
import CoreGraphics

@MainActor
final class MenuWindowRelocator {
    struct MenuWindowSnapshot {
        let id: CGWindowID
        let frame: CGRect
        let ownerPID: pid_t
        let ownerName: String
        let windowName: String
        let layer: Int
        let order: Int
    }

    /// A reveal session owns the pre-reveal baseline and the popup identities
    /// observed after the real status items became visible. It deliberately
    /// does not move, transform, or otherwise mutate any window.
    final class TrackingSession {
        fileprivate let baseline: [CGWindowID: MenuWindowSnapshot]
        fileprivate var trackedWindowIDs = Set<CGWindowID>()
        fileprivate var trackedOwnerByWindow: [CGWindowID: pid_t] = [:]
        fileprivate var trackedOwnerPIDs: Set<pid_t>

        fileprivate init(baseline: [CGWindowID: MenuWindowSnapshot]) {
            self.baseline = baseline
            self.trackedOwnerPIDs = []
        }
    }

    // Standard NSMenu windows are level 101. Some system status items use a
    // native popover hosted at level 23 instead (Wi-Fi does so on the target
    // desktop), so observe both levels while still filtering by baseline and
    // interaction geometry below.
    private let popupWindowLevels: Set<Int> = [
        Int(CGWindowLevelForKey(.popUpMenuWindow)),
        23
    ]

    func beginTrackingSession() -> TrackingSession {
        TrackingSession(baseline: visibleMenuWindowSnapshot())
    }

    func visibleMenuWindowIDs() -> Set<CGWindowID> {
        Set(menuWindows().map(\.id))
    }

    func visibleMenuWindowSnapshot() -> [CGWindowID: MenuWindowSnapshot] {
        Dictionary(uniqueKeysWithValues: menuWindows().map { ($0.id, $0) })
    }

    /// Returns whether a popup relevant to this reveal is currently visible.
    /// Baseline windows are ignored unless WindowServer reports a meaningful
    /// change near the current pointer. New submenus from an already tracked
    /// owner are accepted even when their IDs were not in the baseline.
    func hasRelevantPopup(
        in session: TrackingSession,
        near pointer: CGPoint?
    ) -> Bool {
        let visibleWindows = menuWindows()
        let relevantWindows = visibleWindows.filter { window in
            if session.trackedWindowIDs.contains(window.id) {
                if let expectedOwner = session.trackedOwnerByWindow[window.id],
                   expectedOwner == window.ownerPID {
                    // A persistent popup becomes inactive when it returns to
                    // its baseline geometry or leaves the visible menu area.
                    return isActiveTrackedWindow(window, baseline: session.baseline)
                }
                // The ID was reused by another owner. Let the baseline/new
                // window rules classify the replacement below.
            }

            if let previous = session.baseline[window.id] {
                // Unchanged pre-existing level-101 windows, including ones
                // owned by the current status-item process, are not adopted.
                return windowChanged(from: previous, to: window) &&
                    isNearInteraction(window.frame, pointer)
            }

            if window.ownerPID != 0,
               session.trackedOwnerPIDs.contains(window.ownerPID) {
                return isNearInteraction(window.frame, pointer)
            }

            // A revealed status item may be hosted by Control Center while
            // its client popup reports a different owner. A new popup near
            // the menu-bar interaction point is therefore valid as well.
            return isNearInteraction(window.frame, pointer)
        }

        guard !relevantWindows.isEmpty else { return false }

        session.trackedWindowIDs.formUnion(relevantWindows.map(\.id))
        for window in relevantWindows {
            session.trackedOwnerByWindow[window.id] = window.ownerPID
            if window.ownerPID != 0 {
                session.trackedOwnerPIDs.insert(window.ownerPID)
            }
        }
        return true
    }

    // Kept for manager-card activation compatibility. This is observation
    // only; unlike the rejected experiment, it never relocates a popup.
    func newMenuWindowID(since baseline: Set<CGWindowID>) async -> CGWindowID? {
        for _ in 0..<80 {
            if let window = menuWindows().first(where: { !baseline.contains($0.id) }) {
                return window.id
            }
            if Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    func waitForMenuToClose(_ menuID: CGWindowID) async {
        // The ID comes from newMenuWindowID(), so it was already observed.
        // If it disappears between the two calls, still apply the normal
        // consecutive-missing grace instead of waiting for the emergency cap.
        var hasBeenVisible = true
        var consecutiveMissingChecks = 0

        for _ in 0..<1_200 {
            if Task.isCancelled { return }
            if visibleMenuWindowIDs().contains(menuID) {
                hasBeenVisible = true
                consecutiveMissingChecks = 0
            } else if hasBeenVisible {
                consecutiveMissingChecks += 1
                if consecutiveMissingChecks >= 24 { return }
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private func isActiveTrackedWindow(
        _ window: MenuWindowSnapshot,
        baseline: [CGWindowID: MenuWindowSnapshot]
    ) -> Bool {
        guard isVisibleMenuFrame(window.frame) else { return false }
        guard let previous = baseline[window.id] else { return true }
        return windowChanged(from: previous, to: window)
    }

    private func isNearInteraction(_ frame: CGRect, _ pointer: CGPoint?) -> Bool {
        guard isVisibleMenuFrame(frame) else { return false }

        if let pointer {
            let expanded = frame.insetBy(dx: -260, dy: -320)
            if expanded.contains(pointer) {
                return true
            }

            // Native menus normally open immediately below the top menu bar;
            // this fallback tolerates the pointer being on the status icon
            // while the popup is still appearing.
            return frame.minY <= 80 && abs(frame.midX - pointer.x) <= 320
        }

        return frame.minY <= 320
    }

    private func isVisibleMenuFrame(_ frame: CGRect) -> Bool {
        frame.width > 20 && frame.height > 10 &&
            frame.maxX > frame.minX && frame.maxY > frame.minY
    }

    private func windowChanged(
        from previous: MenuWindowSnapshot,
        to current: MenuWindowSnapshot
    ) -> Bool {
        previous.ownerPID != current.ownerPID ||
            previous.ownerName != current.ownerName ||
            previous.windowName != current.windowName ||
            previous.order != current.order ||
            abs(previous.frame.minX - current.frame.minX) > 0.5 ||
            abs(previous.frame.minY - current.frame.minY) > 0.5 ||
            abs(previous.frame.width - current.frame.width) > 0.5 ||
            abs(previous.frame.height - current.frame.height) > 0.5
    }

    private func menuWindows() -> [MenuWindowSnapshot] {
        guard let list = CGWindowListCopyWindowInfo(
            .optionOnScreenOnly,
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        return list.enumerated().compactMap { order, info in
            guard
                let layer = info[kCGWindowLayer as String] as? Int,
                popupWindowLevels.contains(layer),
                let id = info[kCGWindowNumber as String] as? CGWindowID,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds),
                isVisibleMenuFrame(frame)
            else { return nil }

            return MenuWindowSnapshot(
                id: id,
                frame: frame,
                ownerPID: info[kCGWindowOwnerPID as String] as? pid_t ?? 0,
                ownerName: info[kCGWindowOwnerName as String] as? String ?? "",
                windowName: info[kCGWindowName as String] as? String ?? "",
                layer: layer,
                order: order
            )
        }
    }
}
