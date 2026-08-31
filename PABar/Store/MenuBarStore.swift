import AppKit
import Combine
import Foundation
import ServiceManagement

enum HoverDetectionMethod: String, Codable, CaseIterable, Identifiable {
    case eventDriven = "eventDriven"
    case polling = "polling"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .eventDriven: "事件驱动"
        case .polling: "定时检测"
        }
    }

    var explanation: String {
        switch self {
        case .eventDriven:
            "使用当前触发范围的进入/离开事件；不使用检测间隔。"
        case .polling:
            "按检测间隔检查鼠标是否位于当前触发范围，适合作为兼容模式。"
        }
    }
}

@MainActor
final class MenuBarStore: ObservableObject {
    @Published private(set) var items: [MenuBarItem] = []
    @Published var isExpanded = false
    @Published var searchText = ""
    @Published var showLabels = true {
        didSet { defaults.set(showLabels, forKey: Keys.showLabels) }
    }
    @Published var expandOnHover = false {
        didSet {
            defaults.set(expandOnHover, forKey: Keys.expandOnHover)
            if !expandOnHover, clickStatusItemShowsManager {
                clickStatusItemShowsManager = false
            }
        }
    }
    @Published var clickStatusItemShowsManager = false {
        didSet {
            defaults.set(clickStatusItemShowsManager, forKey: Keys.clickStatusItemShowsManager)
            if clickStatusItemShowsManager, !expandOnHover {
                expandOnHover = true
            }
            if clickStatusItemShowsManager, !hoverOnStatusItem, !hoverOnMenuBarMask {
                hoverOnStatusItem = true
            }
        }
    }
    @Published var collapseOnPointerExit = true {
        didSet { defaults.set(collapseOnPointerExit, forKey: Keys.collapseOnPointerExit) }
    }
    @Published var hoverDetectionMethod = HoverDetectionMethod.polling {
        didSet { defaults.set(hoverDetectionMethod.rawValue, forKey: Keys.hoverDetectionMethod) }
    }
    @Published var hoverOnStatusItem = true {
        didSet { defaults.set(hoverOnStatusItem, forKey: Keys.hoverOnStatusItem) }
    }
    @Published var hoverOnMenuBarMask = false {
        didSet { defaults.set(hoverOnMenuBarMask, forKey: Keys.hoverOnMenuBarMask) }
    }
    @Published var useLeftNotchSpace = false {
        didSet { defaults.set(useLeftNotchSpace, forKey: Keys.useLeftNotchSpace) }
    }
    @Published private(set) var hoverSamplingInterval = MenuBarStore.defaultHoverSamplingInterval
    @Published private(set) var hoverRevealDelay = MenuBarStore.defaultHoverRevealDelay
    @Published private(set) var hoverCollapseDelay = MenuBarStore.defaultHoverCollapseDelay
    @Published var launchAtLogin = false
    @Published var shortcutEnabled = true {
        didSet { defaults.set(shortcutEnabled, forKey: Keys.shortcutEnabled) }
    }
    @Published var systemItemsCollapsed = true
    @Published var privateAPIAvailable = true
    @Published var capturedSystemItems: [CapturedMenuBarItem] = []
    @Published private(set) var menuBarLayout = MenuBarLayoutRecord()
    @Published var screenCapturePermissionGranted = CGPreflightScreenCaptureAccess()
    @Published var accessibilityPermissionGranted = AXIsProcessTrusted()
    @Published var isCapturingSystemItems = false
    @Published var lastError: String?

    private let defaults = UserDefaults.standard
    // Some third-party items are identifiable only for the current launch.
    // Their collected/hidden choice still needs to redraw the manager as soon
    // as the native move finishes, even though it cannot be written durably.
    @Published private var sessionLayoutZones: [CGWindowID: MenuBarLayoutZone] = [:]
    private var knownCapturedNamesByIdentity: [String: String] = [:]

    static let defaultHoverRevealDelay = 0.15
    static let defaultHoverCollapseDelay = 0.4
    static let defaultHoverSamplingInterval = 0.05
    static let hoverRevealDelayRange = 0.05...1.0
    static let hoverCollapseDelayRange = 0.2...2.0
    static let hoverSamplingIntervalRange = 0.02...0.2

    private enum Keys {
        static let items = "menuBarItems.v1"
        static let showLabels = "showLabels"
        static let expandOnHover = "expandOnHover"
        static let clickStatusItemShowsManager = "clickStatusItemShowsManager"
        static let collapseOnPointerExit = "collapseOnPointerExit"
        static let hoverDetectionMethod = "hoverDetectionMethod"
        static let hoverOnStatusItem = "hoverOnStatusItem"
        static let hoverOnMenuBarMask = "hoverOnMenuBarMask"
        static let useLeftNotchSpace = "useLeftNotchSpace"
        static let hoverSamplingInterval = "hoverSamplingInterval"
        static let hoverRevealDelay = "hoverRevealDelay"
        static let hoverCollapseDelay = "hoverCollapseDelay"
        static let shortcutEnabled = "shortcutEnabled"
        static let menuBarLayout = "PABar.MenuBarLayout.v1"
    }

    init() {
        showLabels = defaults.object(forKey: Keys.showLabels) as? Bool ?? true
        expandOnHover = defaults.object(forKey: Keys.expandOnHover) as? Bool ?? false
        clickStatusItemShowsManager = defaults.object(
            forKey: Keys.clickStatusItemShowsManager
        ) as? Bool ?? false
        if clickStatusItemShowsManager {
            expandOnHover = true
        }
        collapseOnPointerExit = defaults.object(forKey: Keys.collapseOnPointerExit) as? Bool ?? true
        hoverDetectionMethod = HoverDetectionMethod(
            rawValue: defaults.string(forKey: Keys.hoverDetectionMethod) ?? ""
        ) ?? .polling
        hoverOnStatusItem = defaults.object(forKey: Keys.hoverOnStatusItem) as? Bool ?? true
        hoverOnMenuBarMask = defaults.object(forKey: Keys.hoverOnMenuBarMask) as? Bool ?? false
        useLeftNotchSpace = defaults.object(forKey: Keys.useLeftNotchSpace) as? Bool ?? false
        if clickStatusItemShowsManager, !hoverOnStatusItem, !hoverOnMenuBarMask {
            hoverOnStatusItem = true
        }
        hoverSamplingInterval = Self.loadClampedDouble(
            from: defaults,
            key: Keys.hoverSamplingInterval,
            defaultValue: Self.defaultHoverSamplingInterval,
            range: Self.hoverSamplingIntervalRange
        )
        hoverRevealDelay = Self.loadClampedDouble(
            from: defaults,
            key: Keys.hoverRevealDelay,
            defaultValue: Self.defaultHoverRevealDelay,
            range: Self.hoverRevealDelayRange
        )
        hoverCollapseDelay = Self.loadClampedDouble(
            from: defaults,
            key: Keys.hoverCollapseDelay,
            defaultValue: Self.defaultHoverCollapseDelay,
            range: Self.hoverCollapseDelayRange
        )
        defaults.set(hoverSamplingInterval, forKey: Keys.hoverSamplingInterval)
        defaults.set(hoverRevealDelay, forKey: Keys.hoverRevealDelay)
        defaults.set(hoverCollapseDelay, forKey: Keys.hoverCollapseDelay)
        defaults.set(hoverDetectionMethod.rawValue, forKey: Keys.hoverDetectionMethod)
        shortcutEnabled = defaults.object(forKey: Keys.shortcutEnabled) as? Bool ?? true
        launchAtLogin = SMAppService.mainApp.status == .enabled

        if let data = defaults.data(forKey: Keys.items),
           let decoded = try? JSONDecoder().decode([MenuBarItem].self, from: data) {
            items = decoded
        } else {
            items = Self.sampleItems
        }

        if let data = defaults.data(forKey: Keys.menuBarLayout),
           let decoded = try? JSONDecoder().decode(MenuBarLayoutRecord.self, from: data),
           decoded.version == MenuBarLayoutRecord.currentVersion {
            menuBarLayout = decoded
        }
    }

    var filteredItems: [MenuBarItem] {
        let sorted = items.sorted { $0.order < $1.order }
        guard !searchText.isEmpty else { return sorted }
        return sorted.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.detail.localizedCaseInsensitiveContains(searchText)
        }
    }

    /// Captured items in the requested logical order. The record is identity
    /// based, while the captured array remains the live WindowServer snapshot.
    func capturedItems(in zone: MenuBarLayoutZone) -> [CapturedMenuBarItem] {
        // Keep the model order in native left-to-right coordinates. Capture
        // discovery is intentionally right-to-left, so relying on insertion
        // order here makes an unpersisted launch disagree with the layout
        // page and causes a later refresh to flip the panel.
        let eligible = capturedSystemItems
            .filter { layoutZone(for: $0) == zone }
            .sorted { lhs, rhs in
                if lhs.originalFrame.minX != rhs.originalFrame.minX {
                    return lhs.originalFrame.minX < rhs.originalFrame.minX
                }
                return lhs.id < rhs.id
            }
        var remaining = eligible
        var ordered: [CapturedMenuBarItem] = []

        for identity in menuBarLayout.identities(in: zone) {
            guard let index = remaining.firstIndex(where: { $0.stableIdentity == identity }) else {
                continue
            }
            ordered.append(remaining.remove(at: index))
        }
        ordered.append(contentsOf: remaining)
        return ordered
    }

    func currentMenuBarLayoutDraft() -> MenuBarLayoutDraft {
        MenuBarLayoutDraft(
            orderedIDs: Dictionary(uniqueKeysWithValues: MenuBarLayoutZone.allCases.map { zone in
                (zone, capturedItems(in: zone).map(\.id))
            })
        )
    }

    /// The ordinary grid keeps hidden items in a separate panel section. Both
    /// that section and search use the same captured, native item models.
    var ordinaryCapturedItems: [CapturedMenuBarItem] {
        Array(capturedItems(in: .visible).reversed()) +
            Array(capturedItems(in: .collected).reversed())
    }

    var hiddenCapturedItems: [CapturedMenuBarItem] {
        Array(capturedItems(in: .hidden).reversed())
    }

    func layoutZone(for item: CapturedMenuBarItem) -> MenuBarLayoutZone {
        guard item.isMovable else { return .visible }
        if let sessionZone = sessionLayoutZones[item.id] {
            return sessionZone
        }
        if let persistedZone = menuBarLayout.zone(for: item.stableIdentity) {
            return persistedZone
        }
        return defaultZone(for: item)
    }

    func layoutZone(for id: CGWindowID) -> MenuBarLayoutZone? {
        capturedSystemItems.first(where: { $0.id == id }).map(layoutZone(for:))
    }

    /// Replace the live capture snapshot. A WindowID is an ephemeral handle:
    /// it may be recycled when another app inserts or removes a status item,
    /// so it has no authority to carry names or layout by itself. The caller
    /// may explicitly authorize only the IDs it just re-identified in a
    /// safe-slot indexing transaction.
    func replaceCapturedSystemItems(
        _ items: [CapturedMenuBarItem],
        authorizingIdentityTransitionsFor authorizedIDs: Set<CGWindowID> = []
    ) {
        let previousByID = Dictionary(
            capturedSystemItems.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let previousByIdentity = Dictionary(
            capturedSystemItems.map { ($0.stableIdentity, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var nextRecord = menuBarLayout
        var nextSessionZones = sessionLayoutZones

        for item in items {
            guard let previous = previousByID[item.id],
                  previous.stableIdentity != item.stableIdentity,
                  !authorizedIDs.contains(item.id)
            else { continue }
            // The same numeric WindowID can now represent an unrelated hosted
            // Item-0. Never let that replacement inherit a session-only zone.
            nextSessionZones.removeValue(forKey: item.id)
        }

        let mergedItems = items.map { item -> CapturedMenuBarItem in
            var merged = item
            let authorizedPrevious: CapturedMenuBarItem? = previousByID[item.id].flatMap { previous -> CapturedMenuBarItem? in
                guard
                    authorizedIDs.contains(item.id),
                    previous.ownerBundleIdentifier == item.ownerBundleIdentifier,
                    previous.windowName == item.windowName
                else { return nil }
                return previous
            }
            let trustedIdentityPrevious = MenuBarLayoutRecord.isPersistableIdentity(
                item.stableIdentity
            ) ? previousByIdentity[item.stableIdentity] : nil
            let previous = authorizedPrevious ?? trustedIdentityPrevious
            if let previous,
               Self.isMeaningfulCapturedName(previous.name),
               !Self.isMeaningfulCapturedName(item.name) {
                merged.name = previous.name
            } else if let knownName = knownCapturedNamesByIdentity[item.stableIdentity],
                      !Self.isMeaningfulCapturedName(item.name) {
                merged.name = knownName
            }

            if Self.isMeaningfulCapturedName(merged.name) {
                knownCapturedNamesByIdentity[merged.stableIdentity] = merged.name
            }
            return merged
        }

        for item in mergedItems {
            guard let previous = previousByID[item.id],
                  authorizedIDs.contains(item.id),
                  previous.ownerBundleIdentifier == item.ownerBundleIdentifier,
                  previous.windowName == item.windowName,
                  previous.stableIdentity != item.stableIdentity
            else { continue }

            let previousZone = layoutZone(for: previous)
            let persistedPreviousZone = nextRecord.zone(for: previous.stableIdentity)
            if MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) {
                if persistedPreviousZone != nil {
                    nextRecord.migrateIdentity(
                        from: previous.stableIdentity,
                        to: item.stableIdentity
                    )
                } else if let sessionZone = nextSessionZones[item.id] {
                    nextRecord.move(identity: item.stableIdentity, to: sessionZone)
                    nextSessionZones.removeValue(forKey: item.id)
                } else if previousZone != defaultZone(for: item) {
                    nextRecord.move(identity: item.stableIdentity, to: previousZone)
                }
            } else {
                nextSessionZones[item.id] = previousZone
            }
        }

        let liveIDs = Set(mergedItems.map(\.id))
        nextSessionZones = nextSessionZones.filter { liveIDs.contains($0.key) }
        capturedSystemItems = mergedItems
        sessionLayoutZones = nextSessionZones
        applyMenuBarLayout(nextRecord)
    }

    private static func isMeaningfulCapturedName(_ name: String) -> Bool {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        if ["系统项目", "菜单栏项目", "Item-0", "控制中心", "Control Center"].contains(normalized) {
            return false
        }
        if normalized.hasPrefix("owner:") || normalized.contains("window=") {
            return false
        }
        let looksLikeBundleIdentifier = normalized.split(separator: ".").count >= 2 &&
            normalized.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
        return !looksLikeBundleIdentifier
    }

    func updateCapturedSystemItem(
        _ item: CapturedMenuBarItem,
        authorizingIdentityTransition: Bool = false
    ) {
        guard let index = capturedSystemItems.firstIndex(where: { $0.id == item.id }) else {
            return
        }
        var updated = capturedSystemItems
        updated[index] = item
        replaceCapturedSystemItems(
            updated,
            authorizingIdentityTransitionsFor: authorizingIdentityTransition
                ? [item.id]
                : []
        )
    }

    func updateCapturedSystemItemIdentity(_ id: CGWindowID, to identity: String) {
        guard var item = capturedSystemItems.first(where: { $0.id == id }) else { return }
        item.stableIdentity = identity
        updateCapturedSystemItem(item, authorizingIdentityTransition: true)
    }

    /// Commit a zone only after the caller has confirmed the corresponding
    /// native movement (or confirmed that the item was already collected).
    /// Unsafe identities stay in the current session and are never persisted.
    @discardableResult
    func commitLayoutMovement(
        _ id: CGWindowID,
        to zone: MenuBarLayoutZone,
        at requestedIndex: Int? = nil,
        persist: Bool = true
    ) -> Bool {
        guard let item = capturedSystemItems.first(where: { $0.id == id }),
              item.isMovable
        else { return false }

        if MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) {
            var updated = menuBarLayout
            updated.move(
                identity: item.stableIdentity,
                to: zone,
                at: requestedIndex
            )
            sessionLayoutZones.removeValue(forKey: id)
            applyMenuBarLayout(updated, persist: persist)
        } else {
            sessionLayoutZones[id] = zone
        }
        return true
    }

    /// Commit a complete, validated session proposal. Current captured
    /// identities are replaced in the durable order while absent identities
    /// remain available for startup restoration.
    @discardableResult
    func commitMenuBarLayoutDraft(
        _ draft: MenuBarLayoutDraft,
        persist: Bool = true
    ) -> Bool {
        let currentItems = capturedSystemItems
        let currentIDs = Set(currentItems.map(\.id))
        guard currentItems.count == currentIDs.count,
              draft.allIDs.count == currentItems.count,
              Set(draft.allIDs) == currentIDs
        else { return false }

        for item in currentItems where !item.isMovable {
            guard draft.zone(for: item.id) == .visible else { return false }
        }

        var updated = menuBarLayout
        for item in currentItems where
            item.isMovable && MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) {
            updated.remove(identity: item.stableIdentity)
        }

        for zone in MenuBarLayoutZone.allCases {
            let identities = draft.ids(in: zone).compactMap { id -> String? in
                guard let item = currentItems.first(where: { $0.id == id }),
                      item.isMovable,
                      MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity)
                else { return nil }
                return item.stableIdentity
            }
            var order = updated.identities(in: zone)
            order.append(contentsOf: identities)
            updated.setOrder(order, for: zone)
        }

        for item in currentItems where item.isMovable {
            guard let zone = draft.zone(for: item.id) else { return false }
            if MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) {
                sessionLayoutZones.removeValue(forKey: item.id)
            } else {
                sessionLayoutZones[item.id] = zone
            }
        }

        applyMenuBarLayout(
            updated,
            persist: persist,
            forcePersist: persist
        )
        return true
    }

    /// Reorder within a logical zone without attempting a native broad drag.
    /// Visible order is durable and is used by the established startup
    /// restoration path; the current native order is intentionally unchanged.
    @discardableResult
    func reorderCapturedSystemItem(
        _ id: CGWindowID,
        in zone: MenuBarLayoutZone,
        at requestedIndex: Int?
    ) -> Bool {
        guard let item = capturedSystemItems.first(where: { $0.id == id }),
              item.isMovable,
              layoutZone(for: item) == zone,
              MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity)
        else { return false }

        var order = capturedItems(in: zone)
            .compactMap { item -> String? in
                guard MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) else {
                    return nil
                }
                return item.stableIdentity
            }
        order.removeAll { $0 == item.stableIdentity }
        let index = min(max(requestedIndex ?? order.count, 0), order.count)
        order.insert(item.stableIdentity, at: index)

        var updated = menuBarLayout
        updated.setOrder(order, for: zone)
        applyMenuBarLayout(updated)
        return true
    }

    func persistableLayoutIdentities(in zone: MenuBarLayoutZone) -> [String] {
        capturedItems(in: zone).compactMap { item in
            guard MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) else {
                return nil
            }
            return item.stableIdentity
        }
    }

    private func defaultZone(for item: CapturedMenuBarItem) -> MenuBarLayoutZone {
        // A newly launched status item can make AppKit reflow an older hidden
        // item across the divider. Physical position is therefore not user
        // intent. Fixed items remain visible; every new movable identity starts
        // collected until the user explicitly pins it or a saved identity is
        // restored from the durable layout.
        item.isMovable ? .collected : .visible
    }

    /// Apply a record, materialize newly discovered safe identities, and save
    /// exactly once when the resulting record differs from the old one.
    /// Keeping the old/new comparison here prevents a real move from being
    /// lost when materialization itself has nothing new to add.
    private func applyMenuBarLayout(
        _ requested: MenuBarLayoutRecord,
        persist: Bool = true,
        forcePersist: Bool = false
    ) {
        let original = menuBarLayout
        if requested != menuBarLayout {
            menuBarLayout = requested
        }

        var updated = menuBarLayout
        for zone in MenuBarLayoutZone.allCases {
            var order = updated.identities(in: zone).filter {
                MenuBarLayoutRecord.isPersistableIdentity($0)
            }
            for item in capturedItems(in: zone)
            where MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) &&
                !order.contains(item.stableIdentity) {
                order.append(item.stableIdentity)
            }
            updated.setOrder(order, for: zone)
        }
        if updated != menuBarLayout {
            menuBarLayout = updated
        }
        if persist, (forcePersist || menuBarLayout != original) {
            saveMenuBarLayout()
        }
    }

    private func saveMenuBarLayout() {
        guard let data = try? JSONEncoder().encode(menuBarLayout) else { return }
        defaults.set(data, forKey: Keys.menuBarLayout)
    }

    func items(in visibility: ItemVisibility) -> [MenuBarItem] {
        filteredItems.filter { $0.visibility == visibility }
    }

    func move(_ id: UUID, to visibility: ItemVisibility) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].visibility = visibility
        items[index].order = (items.filter { $0.visibility == visibility }.map(\ .order).max() ?? -1) + 1
        normalizeAndSave()
    }

    func move(in visibility: ItemVisibility, from source: IndexSet, to destination: Int) {
        var section = items(in: visibility)
        section.move(fromOffsets: source, toOffset: destination)
        for (index, item) in section.enumerated() {
            if let original = items.firstIndex(where: { $0.id == item.id }) {
                items[original].order = index
            }
        }
        normalizeAndSave()
    }

    func toggleEnabled(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isEnabled.toggle()
        save()
    }

    func reset() {
        items = Self.sampleItems
        isExpanded = false
        searchText = ""
        clickStatusItemShowsManager = false
        expandOnHover = false
        hoverOnStatusItem = true
        hoverOnMenuBarMask = false
        useLeftNotchSpace = false
        hoverDetectionMethod = .polling
        resetHoverSensitivityDefaults()
        save()
    }

    func resetHoverSensitivityDefaults() {
        setHoverSamplingInterval(Self.defaultHoverSamplingInterval)
        setHoverRevealDelay(Self.defaultHoverRevealDelay)
        setHoverCollapseDelay(Self.defaultHoverCollapseDelay)
        collapseOnPointerExit = true
    }

    func setHoverSamplingInterval(_ value: Double) {
        let clamped = Self.clamp(
            value,
            to: Self.hoverSamplingIntervalRange,
            fallback: Self.defaultHoverSamplingInterval
        )
        hoverSamplingInterval = clamped
        defaults.set(clamped, forKey: Keys.hoverSamplingInterval)
    }

    func setHoverRevealDelay(_ value: Double) {
        let clamped = Self.clamp(
            value,
            to: Self.hoverRevealDelayRange,
            fallback: Self.defaultHoverRevealDelay
        )
        hoverRevealDelay = clamped
        defaults.set(clamped, forKey: Keys.hoverRevealDelay)
    }

    func setHoverCollapseDelay(_ value: Double) {
        let clamped = Self.clamp(
            value,
            to: Self.hoverCollapseDelayRange,
            fallback: Self.defaultHoverCollapseDelay
        )
        hoverCollapseDelay = clamped
        defaults.set(clamped, forKey: Keys.hoverCollapseDelay)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            lastError = "无法更新登录项：\(error.localizedDescription)"
        }
    }

    private func normalizeAndSave() {
        for visibility in ItemVisibility.allCases {
            let section = items.filter { $0.visibility == visibility }.sorted { $0.order < $1.order }
            for (index, item) in section.enumerated() {
                if let original = items.firstIndex(where: { $0.id == item.id }) {
                    items[original].order = index
                }
            }
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Keys.items)
        }
        objectWillChange.send()
    }

    private static func loadClampedDouble(
        from defaults: UserDefaults,
        key: String,
        defaultValue: Double,
        range: ClosedRange<Double>
    ) -> Double {
        let storedValue = (defaults.object(forKey: key) as? NSNumber)?.doubleValue ?? defaultValue
        return clamp(storedValue, to: range, fallback: defaultValue)
    }

    private static func clamp(
        _ value: Double,
        to range: ClosedRange<Double>,
        fallback: Double
    ) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    static let sampleItems: [MenuBarItem] = [
        .init(name: "Wi-Fi", detail: "已连接 · Studio 5G", symbol: "wifi", tintHex: "5B8DEF", visibility: .shown, order: 0),
        .init(name: "声音", detail: "MacBook Pro 扬声器", symbol: "speaker.wave.2.fill", tintHex: "8B7CF6", visibility: .shown, order: 1),
        .init(name: "电池", detail: "已充电 82%", symbol: "battery.75percent", tintHex: "41B883", visibility: .shown, order: 2),
        .init(name: "专注模式", detail: "未开启", symbol: "moon.fill", tintHex: "6A70D6", visibility: .tucked, order: 0),
        .init(name: "AirDrop", detail: "仅限联系人", symbol: "airdrop", tintHex: "2EA8E5", visibility: .tucked, order: 1),
        .init(name: "时间机器", detail: "上次备份：今天 11:40", symbol: "clock.arrow.circlepath", tintHex: "49A078", visibility: .tucked, order: 2),
        .init(name: "VPN", detail: "未连接", symbol: "shield.lefthalf.filled", tintHex: "F0A04B", visibility: .hidden, order: 0),
        .init(name: "蓝牙", detail: "3 台设备已连接", symbol: "bolt.horizontal.fill", tintHex: "3C8DFF", visibility: .hidden, order: 1)
    ]
}
