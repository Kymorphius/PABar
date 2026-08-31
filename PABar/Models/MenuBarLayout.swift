import CoreGraphics
import Foundation

/// The logical destinations exposed by the menu-bar layout page.
///
/// Each zone has a distinct native location. `hidden` sits behind a second,
/// permanent divider so an ordinary collection reveal does not expose it.
enum MenuBarLayoutZone: String, Codable, CaseIterable, Identifiable, Equatable {
    case visible
    case collected
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .visible: "显示的项目"
        case .collected: "收纳的项目"
        case .hidden: "隐藏的项目"
        }
    }

    var subtitle: String {
        switch self {
        case .visible:
            "显示在刘海右侧；顺序将在下次启动时恢复"
        case .collected:
            "收纳后显示在 PABar 面板和搜索中"
        case .hidden:
            "普通展开时仍保持隐藏，可通过搜索找到"
        }
    }

    var symbol: String {
        switch self {
        case .visible: "eye.fill"
        case .collected: "archivebox.fill"
        case .hidden: "eye.slash.fill"
        }
    }
}

/// A session-scoped layout proposal. Unlike `MenuBarLayoutRecord`, this value
/// deliberately uses the current capture's WindowIDs so a panel edit cannot
/// be mistaken for a durable restoration identity.
struct MenuBarLayoutDraft: Equatable {
    private(set) var orderedIDs: [MenuBarLayoutZone: [CGWindowID]]

    init(orderedIDs: [MenuBarLayoutZone: [CGWindowID]] = [:]) {
        self.orderedIDs = orderedIDs
        normalize()
    }

    func ids(in zone: MenuBarLayoutZone) -> [CGWindowID] {
        orderedIDs[zone] ?? []
    }

    var allIDs: [CGWindowID] {
        MenuBarLayoutZone.allCases.flatMap { ids(in: $0) }
    }

    func zone(for id: CGWindowID) -> MenuBarLayoutZone? {
        MenuBarLayoutZone.allCases.first { ids(in: $0).contains(id) }
    }

    /// Move one captured item within the proposal only. The normalized value
    /// remains duplicate-free even when a caller supplies an invalid index or
    /// an item that is already in another well.
    @discardableResult
    mutating func move(
        _ id: CGWindowID,
        to destinationZone: MenuBarLayoutZone,
        at requestedIndex: Int? = nil
    ) -> Bool {
        guard zone(for: id) != nil else { return false }
        let original = self

        remove(id)
        var destination = ids(in: destinationZone)
        let index = min(max(requestedIndex ?? destination.count, 0), destination.count)
        destination.insert(id, at: index)
        orderedIDs[destinationZone] = destination
        normalize()
        return self != original
    }

    private mutating func remove(_ id: CGWindowID) {
        for zone in MenuBarLayoutZone.allCases {
            orderedIDs[zone]?.removeAll { $0 == id }
        }
    }

    private mutating func normalize() {
        var seen = Set<CGWindowID>()
        for zone in MenuBarLayoutZone.allCases {
            let normalized = ids(in: zone).filter { id in
                seen.insert(id).inserted
            }
            orderedIDs[zone] = normalized
        }
    }
}

/// Durable, identity-only layout data. Window IDs are deliberately absent:
/// they are session-scoped WindowServer handles and cannot safely be restored
/// after relaunch.
struct MenuBarLayoutRecord: Codable, Equatable {
    static let currentVersion = 2

    var version: Int
    private(set) var orderedIdentities: [MenuBarLayoutZone: [String]]

    init(
        version: Int = MenuBarLayoutRecord.currentVersion,
        orderedIdentities: [MenuBarLayoutZone: [String]] = [:]
    ) {
        self.version = version
        self.orderedIdentities = orderedIdentities
        normalize()
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case orderedIdentities
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        orderedIdentities = try container.decodeIfPresent(
            [MenuBarLayoutZone: [String]].self,
            forKey: .orderedIdentities
        ) ?? [:]
        if version == 1 {
            // v1 inherited capture discovery's right-to-left array order even
            // though native reorder code consumes left-to-right order. v2
            // makes that contract explicit and preserves existing layouts by
            // reversing each legacy zone exactly once while decoding.
            for zone in MenuBarLayoutZone.allCases {
                orderedIdentities[zone] = Array(
                    (orderedIdentities[zone] ?? []).reversed()
                )
            }
            version = Self.currentVersion
        }
        normalize(stampVersion: false)
    }

    func identities(in zone: MenuBarLayoutZone) -> [String] {
        orderedIdentities[zone] ?? []
    }

    func zone(for identity: String) -> MenuBarLayoutZone? {
        MenuBarLayoutZone.allCases.first { identities(in: $0).contains(identity) }
    }

    /// The layout may persist only an identity that has a durable AX marker.
    /// Size and slot suffixes are disambiguators for the current session and
    /// must not become startup restoration guesses.
    static func isPersistableIdentity(_ identity: String) -> Bool {
        guard !identity.isEmpty,
              identity.contains("|ax="),
              !identity.contains("|size="),
              !identity.contains("|slot=")
        else { return false }

        guard let windowMarker = identity.range(of: "|window=") else {
            return false
        }
        let windowName = identity[windowMarker.upperBound...]
            .split(separator: "|", maxSplits: 1)
            .first
            .map(String.init) ?? ""
        return !CapturedMenuBarItem.fixedWindowNames.contains(windowName)
    }

    mutating func move(
        identity: String,
        to zone: MenuBarLayoutZone,
        at requestedIndex: Int? = nil
    ) {
        remove(identity: identity)
        var destination = identities(in: zone)
        let index = min(max(requestedIndex ?? destination.count, 0), destination.count)
        destination.insert(identity, at: index)
        orderedIdentities[zone] = destination
        normalize()
    }

    mutating func setOrder(_ identities: [String], for zone: MenuBarLayoutZone) {
        orderedIdentities[zone] = identities
        normalize()
    }

    /// Replace an identity while retaining its zone and relative order. This
    /// is used when safe-slot learning improves an item's stable identity.
    mutating func migrateIdentity(from oldIdentity: String, to newIdentity: String) {
        guard oldIdentity != newIdentity else { return }

        var oldZone: MenuBarLayoutZone?
        var oldIndex: Int?
        for zone in MenuBarLayoutZone.allCases {
            if let index = identities(in: zone).firstIndex(of: oldIdentity) {
                oldZone = zone
                oldIndex = index
                break
            }
        }

        remove(identity: oldIdentity)
        remove(identity: newIdentity)
        guard let oldZone else {
            normalize()
            return
        }

        var destination = identities(in: oldZone)
        let index = min(max(oldIndex ?? destination.count, 0), destination.count)
        destination.insert(newIdentity, at: index)
        orderedIdentities[oldZone] = destination
        normalize()
    }

    mutating func remove(identity: String) {
        for zone in MenuBarLayoutZone.allCases {
            orderedIdentities[zone]?.removeAll { $0 == identity }
        }
    }

    private mutating func normalize(stampVersion: Bool = true) {
        var seen = Set<String>()
        for zone in MenuBarLayoutZone.allCases {
            let normalized = identities(in: zone).filter { identity in
                !identity.isEmpty && seen.insert(identity).inserted
            }
            orderedIdentities[zone] = normalized
        }
        if stampVersion {
            version = Self.currentVersion
        }
    }
}
