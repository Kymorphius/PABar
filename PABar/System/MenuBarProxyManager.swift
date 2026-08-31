import AppKit

@MainActor
final class MenuBarProxyManager {
    private enum Keys {
        static let pinnedIdentities = "PABar.PinnedMenuBarItemIdentities.v1"
    }

    private let defaults = UserDefaults.standard
    private var pinnedIdentities: [String]
    // This map is session-only. It lets an explicit collect undo a pin even
    // when the live item has just crossed the divider and AX no longer
    // exposes the metadata used for persistence; no window ID is stored.
    private var runtimePinnedIdentities: [CGWindowID: String] = [:]

    private static let axIdentityMarker = "|ax="
    private static let sizedIdentityMarker = "|size="
    private static let ambiguousIdentityMarker = "|slot="

    init() {
        let storedIdentities = defaults.stringArray(forKey: Keys.pinnedIdentities) ?? []
        pinnedIdentities = storedIdentities
        removeLegacyProxyPreferences()

        // Migrate identities written by the earlier implementation. A
        // generic owner/window name, a size-qualified identity, or a slot
        // ordinal is not sufficient to restore a hosted Item-0 safely.
        pinnedIdentities = pinnedIdentities.reduce(into: [String]()) { result, identity in
            guard canSafelyRestore(identity: identity), !result.contains(identity) else { return }
            result.append(identity)
        }
        if pinnedIdentities != storedIdentities {
            save()
        }
    }

    func isPinned(_ item: CapturedMenuBarItem) -> Bool {
        item.isMovable && canSafelyRestore(item) && pinnedIdentities.contains(item.stableIdentity)
    }

    var restorableSavedIdentities: Set<String> {
        Set(restorableSavedIdentityOrder)
    }

    var restorableSavedIdentityOrder: [String] {
        pinnedIdentities.filter(canSafelyRestore(identity:))
    }

    func canSafelyRestore(identity: String) -> Bool {
        guard
            let axMarkerRange = identity.range(of: Self.axIdentityMarker),
            axMarkerRange.upperBound < identity.endIndex
        else {
            return false
        }

        return !identity.contains(Self.sizedIdentityMarker) &&
            !identity.contains(Self.ambiguousIdentityMarker) &&
            !isFixedStableIdentity(identity)
    }

    func canSafelyRestore(_ item: CapturedMenuBarItem) -> Bool {
        // Only a unique AX-derived base is restorable. Size and slot suffixes
        // are live-list disambiguators; their values can change when an item
        // crosses PABar.HiddenDivider or when hosted content reflows.
        canSafelyRestore(identity: item.stableIdentity)
    }

    func pin(_ item: CapturedMenuBarItem, replacing previousIdentity: String? = nil) {
        guard item.isMovable else { return }
        runtimePinnedIdentities[item.id] = item.stableIdentity
        var changed = false

        // Keep the live item in place even when no unique AX identity exists,
        // but never persist an ambiguous restoration target.
        if canSafelyRestore(item) {
            if let previousIdentity, previousIdentity != item.stableIdentity,
               let previousIndex = pinnedIdentities.firstIndex(of: previousIdentity) {
                pinnedIdentities.remove(at: previousIndex)
                pinnedIdentities.removeAll { $0 == item.stableIdentity }
                pinnedIdentities.insert(item.stableIdentity, at: min(previousIndex, pinnedIdentities.count))
                changed = true
            } else if !pinnedIdentities.contains(item.stableIdentity) {
                // pinDestination is immediately beside PABar.Control, so a
                // newly pinned item is also the rightmost resident item.
                pinnedIdentities.append(item.stableIdentity)
                changed = true
            }
        }
        if changed {
            save()
        }
    }

    func unpin(_ item: CapturedMenuBarItem) {
        var identities = [item.stableIdentity]
        if let runtimeIdentity = runtimePinnedIdentities.removeValue(forKey: item.id) {
            identities.append(runtimeIdentity)
        }

        var changed = false
        for identity in identities {
            changed = remove(identity: identity) || changed
        }
        if changed {
            save()
        }
    }

    func unpin(identity: String) {
        guard remove(identity: identity) else { return }
        save()
    }

    /// Replace the positions occupied by the currently visible resident
    /// subset, while leaving temporarily absent identities in their existing
    /// slots and preserving their relative order.
    func mergeVisibleOrder(_ visibleIdentities: [String]) {
        var uniqueVisibleIdentities: [String] = []
        var seen = Set<String>()
        for identity in visibleIdentities {
            guard
                canSafelyRestore(identity: identity),
                pinnedIdentities.contains(identity),
                seen.insert(identity).inserted
            else { continue }
            uniqueVisibleIdentities.append(identity)
        }
        guard !uniqueVisibleIdentities.isEmpty else { return }

        let visibleSet = Set(uniqueVisibleIdentities)
        let visiblePositions = pinnedIdentities.indices.filter {
            visibleSet.contains(pinnedIdentities[$0])
        }
        guard visiblePositions.count == uniqueVisibleIdentities.count else { return }

        var updated = pinnedIdentities
        for (position, identity) in zip(visiblePositions, uniqueVisibleIdentities) {
            updated[position] = identity
        }
        guard updated != pinnedIdentities else { return }
        pinnedIdentities = updated
        save()
    }

    private func save() {
        defaults.set(pinnedIdentities, forKey: Keys.pinnedIdentities)
    }

    private func remove(identity: String) -> Bool {
        let originalCount = pinnedIdentities.count
        pinnedIdentities.removeAll { $0 == identity }
        return pinnedIdentities.count != originalCount
    }

    private func isFixedStableIdentity(_ identity: String) -> Bool {
        guard let markerRange = identity.range(of: "|window=") else { return false }
        let remainder = identity[markerRange.upperBound...]
        let windowName = remainder.split(separator: "|", maxSplits: 1).first.map(String.init) ?? ""
        return CapturedMenuBarItem.fixedWindowNames.contains(windowName)
    }

    /// Older builds persisted one NSStatusItem per captured CGWindowID. Those
    /// names are no longer read or recreated, but remove their targeted
    /// visibility/position records so AppKit cannot resurrect stale proxies.
    private func removeLegacyProxyPreferences() {
        let legacyPrefixes = [
            "NSStatusItem Preferred Position PABar.Proxy.",
            "NSStatusItem Visible PABar.Proxy.",
            "NSStatusItem VisibleCC PABar.Proxy."
        ]

        for key in defaults.dictionaryRepresentation().keys
        where legacyPrefixes.contains(where: { key.hasPrefix($0) }) {
            defaults.removeObject(forKey: key)
        }
    }
}
