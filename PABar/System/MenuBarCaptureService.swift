import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import ScreenCaptureKit

// Obsoleted from the public SDK in macOS 15, but still exported by CoreGraphics.
// The single-window form captures status items that ScreenCaptureKit omits.
@_silgen_name("CGWindowListCreateImage")
private func PrivateCGWindowListCreateImage(
    _ screenBounds: CGRect,
    _ listOption: CGWindowListOption,
    _ windowID: CGWindowID,
    _ imageOption: CGWindowImageOption
) -> CGImage?

@_silgen_name("CGWindowListCreateImageFromArray")
private func PrivateCGWindowListCreateImageFromArray(
    _ screenBounds: CGRect,
    _ windowArray: CFArray,
    _ imageOption: CGWindowImageOption
) -> CGImage?

private typealias CGSMainConnectionIDFunction = @convention(c) () -> Int32
private typealias CGSGetScreenRectForWindowFunction = @convention(c) (
    Int32,
    CGWindowID,
    UnsafeMutablePointer<CGRect>
) -> Int32

@MainActor
private final class WindowServerCaptureBridge {
    static let shared = WindowServerCaptureBridge()

    private let skyLightHandle: UnsafeMutableRawPointer?
    private let connectionID: Int32?
    private let getScreenRectForWindow: CGSGetScreenRectForWindowFunction?

    private init() {
        let handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY | RTLD_LOCAL
        )
        skyLightHandle = handle

        if let handle,
           let mainConnection = Self.resolve(
               handle,
               name: "CGSMainConnectionID",
               as: CGSMainConnectionIDFunction.self
           ),
           let getScreenRect = Self.resolve(
               handle,
               name: "CGSGetScreenRectForWindow",
               as: CGSGetScreenRectForWindowFunction.self
           ) {
            connectionID = mainConnection()
            getScreenRectForWindow = getScreenRect
        } else {
            connectionID = nil
            getScreenRectForWindow = nil
        }
    }

    func capture(windowID: CGWindowID) -> CGImage? {
        guard
            let connectionID,
            let getScreenRectForWindow,
            connectionID != 0
        else { return nil }

        var exactRect = CGRect.zero
        let error = withUnsafeMutablePointer(to: &exactRect) { rectPointer in
            getScreenRectForWindow(connectionID, windowID, rectPointer)
        }
        guard
            error == 0,
            exactRect.width > 0,
            exactRect.height > 0,
            exactRect.minX.isFinite,
            exactRect.maxX.isFinite,
            exactRect.minY.isFinite,
            exactRect.maxY.isFinite
        else { return nil }

        var rawWindowIDs = [UnsafeRawPointer(bitPattern: UInt(windowID))]
        guard let rawIDArray = rawWindowIDs.withUnsafeMutableBufferPointer({ buffer in
            CFArrayCreate(kCFAllocatorDefault, buffer.baseAddress, buffer.count, nil)
        }) else {
            return nil
        }

        return PrivateCGWindowListCreateImageFromArray(
            exactRect,
            rawIDArray,
            [.boundsIgnoreFraming, .bestResolution]
        )
    }

    private static func resolve<T>(
        _ handle: UnsafeMutableRawPointer,
        name: String,
        as type: T.Type
    ) -> T? {
        guard let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }
}

private struct MenuExtraApplicationSnapshot: Sendable {
    let processIdentifier: pid_t
    let localizedName: String
    let bundleIdentifier: String
    let bundleURL: URL?
    let usesEnclosingApplicationIdentity: Bool
}

private struct MenuExtraDisplayCandidate: Sendable {
    let frame: CGRect
    let processIdentifier: pid_t
    let applicationName: String
    let bundleIdentifier: String
    let bundleURL: URL?
    let usesEnclosingApplicationIdentity: Bool
    let accessibilityIdentity: String?
    let itemTitle: String?
    let itemDescription: String?
    let itemHelp: String?
}

private final class MenuExtraCandidateCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var candidates: [MenuExtraDisplayCandidate] = []

    func append(contentsOf newCandidates: [MenuExtraDisplayCandidate]) {
        guard !newCandidates.isEmpty else { return }
        lock.lock()
        candidates.append(contentsOf: newCandidates)
        lock.unlock()
    }

    func snapshot() -> [MenuExtraDisplayCandidate] {
        lock.lock()
        defer { lock.unlock() }
        return candidates
    }
}

@MainActor
final class MenuBarCaptureService {
    enum MenuBarMoveDestination {
        case resident
        case collected
        case hidden
    }

    private struct StableIdentityCacheEntry {
        let identity: String
        let windowName: String
        let ownerBundleIdentifier: String
        let ownerPID: pid_t
        let width: CGFloat
        let height: CGFloat

        func matches(_ metadata: WindowMetadata) -> Bool {
            // Item-0 is a transient host label while a third-party extra is
            // behind the notch; the WindowID plus owner/PID/size tuple still
            // identifies the same status window without trusting that label.
            (metadata.windowName == windowName ||
                metadata.windowName == "Item-0" ||
                windowName == "Item-0") &&
                metadata.ownerBundleIdentifier == ownerBundleIdentifier &&
                metadata.ownerPID == ownerPID &&
                abs(metadata.frame.height - height) < 0.5
        }

        func matches(_ item: CapturedMenuBarItem) -> Bool {
                item.windowName == windowName &&
                item.ownerBundleIdentifier == ownerBundleIdentifier &&
                item.ownerPID == ownerPID &&
                abs(item.originalFrame.height - height) < 0.5
        }
    }

    private struct SessionGlyphImage {
        let image: NSImage
        let stableIdentity: String
        let windowName: String
        let ownerBundleIdentifier: String
        let ownerPID: pid_t
        let width: CGFloat
        let height: CGFloat

        func matches(_ item: CapturedMenuBarItem) -> Bool {
            item.stableIdentity == stableIdentity &&
                item.windowName == windowName &&
                item.ownerBundleIdentifier == ownerBundleIdentifier &&
                item.ownerPID == ownerPID &&
                abs(item.originalFrame.width - width) < 0.5 &&
                abs(item.originalFrame.height - height) < 0.5
        }
    }

    private struct PreDividerMenuExtraObservation {
        let candidate: MenuExtraDisplayCandidate
        let windowName: String
        let ownerBundleIdentifier: String
        let ownerPID: pid_t
        let width: CGFloat
        let height: CGFloat

        func matches(_ metadata: WindowMetadata) -> Bool {
            metadata.windowName == windowName &&
                metadata.ownerBundleIdentifier == ownerBundleIdentifier &&
                metadata.ownerPID == ownerPID &&
                abs(metadata.frame.height - height) < 0.5
        }
    }

    private struct ConfirmedDisplayNameObservation {
        let displayName: String
        let windowID: CGWindowID
        let ownerBundleIdentifier: String
        let windowName: String
        let ownerPID: pid_t
        let height: CGFloat
        let candidateBundleIdentifier: String
        let candidateProcessIdentifier: pid_t

        func matches(_ metadata: WindowMetadata) -> Bool {
            metadata.windowID == windowID &&
                metadata.ownerBundleIdentifier == ownerBundleIdentifier &&
                metadata.windowName == windowName &&
                metadata.ownerPID == ownerPID &&
                abs(metadata.frame.height - height) < 0.5
        }
    }

    private struct PersistedMenuExtraAlias: Codable, Equatable {
        let observedWindowID: CGWindowID
        let ownerBundleIdentifier: String
        let windowName: String
        let ownerPID: pid_t
        let width: CGFloat
        let height: CGFloat
        let candidateBundleIdentifier: String
        let candidateProcessIdentifier: pid_t
        let displayName: String
        let accessibilityIdentity: String
        let verification: String?
    }

    private enum SavedIdentityResolution: Equatable {
        case present
        case absent
        case ambiguous
    }

    private struct SavedIdentityCacheObservation {
        let resolution: SavedIdentityResolution
        let windowID: CGWindowID?
        let entry: StableIdentityCacheEntry?
        let signature: String
        let stableSignature: String
    }

    private struct SavedIdentityDescriptor {
        let ownerBundleIdentifier: String
        let windowName: String
        let accessibilityIdentity: String
    }

    // CGWindowID is used only as an ephemeral lookup key for this process.
    // The persisted value is the durable AX-derived identity, never the ID.
    private var sessionIdentityCache: [CGWindowID: StableIdentityCacheEntry] = [:]
    private var sessionGlyphImages: [CGWindowID: SessionGlyphImage] = [:]
    private var menuExtraDisplayCandidates: [MenuExtraDisplayCandidate] = []
    private var preDividerMenuExtraCandidates: [CGWindowID: PreDividerMenuExtraObservation] = [:]
    private var currentEnclosingApplicationGlyphPairs:
        [CGWindowID: MenuExtraDisplayCandidate] = [:]
    private var currentDuplicateApplicationNamePairs:
        [CGWindowID: MenuExtraDisplayCandidate] = [:]
    private var menuExtraAXOwnerPIDs: [CGWindowID: pid_t] = [:]
    private var persistedMenuExtraAliases: [String: PersistedMenuExtraAlias] = [:]
    private var persistedDisplayNames: [String: String] = [:]
    private var persistedNativeGlyphs: [String: NSImage] = [:]
    private var persistedNativeGlyphAliases: [String: NSImage] = [:]
    private var confirmedDisplayNames: [String: String] = [:]
    private var confirmedDisplayNameObservations: [CGWindowID: ConfirmedDisplayNameObservation] = [:]
    private var glyphCacheNeedsFlush = false

    private static let persistedNativeGlyphsKey = "capturedNativeGlyphs.v1"
    private static let persistedNativeGlyphAliasesKey = "capturedNativeGlyphAliases.v1"
    private static let persistedMenuExtraAliasesKey = "capturedMenuExtraAliases.v1"
    private static let persistedDisplayNamesKey = "capturedMenuExtraDisplayNames.v1"
    private static let maximumPersistedNativeGlyphs = 96
    private static let maximumPersistedMenuExtraAliases = 128
    private static let maximumPersistedDisplayNames = 128

    enum CaptureError: LocalizedError {
        case permissionRequired

        var errorDescription: String? {
            switch self {
            case .permissionRequired: "需要“屏幕与系统音频录制”权限才能显示收纳图标。"
            }
        }
    }

    init() {
        let encoded = UserDefaults.standard.dictionary(
            forKey: Self.persistedNativeGlyphsKey
        ) as? [String: Data] ?? [:]
        persistedNativeGlyphs = encoded.compactMapValues(NSImage.init(data:))
        let encodedAliases = UserDefaults.standard.dictionary(
            forKey: Self.persistedNativeGlyphAliasesKey
        ) as? [String: Data] ?? [:]
        persistedNativeGlyphAliases = encodedAliases.compactMapValues(NSImage.init(data:))
        if let data = UserDefaults.standard.data(forKey: Self.persistedMenuExtraAliasesKey),
           let aliases = try? JSONDecoder().decode(
               [String: PersistedMenuExtraAlias].self,
               from: data
           ) {
            persistedMenuExtraAliases = aliases
                .sorted { $0.key < $1.key }
                .suffix(Self.maximumPersistedMenuExtraAliases)
                .reduce(into: [:]) { result, entry in
                    result[entry.key] = entry.value
                }
        }
        if let data = UserDefaults.standard.data(forKey: Self.persistedDisplayNamesKey),
           let names = try? JSONDecoder().decode([String: String].self, from: data) {
            persistedDisplayNames = names
                .filter { Self.isPersistableNameIdentity($0.key) && Self.isMeaningfulDisplayName($0.value) }
                .sorted { $0.key < $1.key }
                .suffix(Self.maximumPersistedDisplayNames)
                .reduce(into: [:]) { result, entry in
                    result[entry.key] = entry.value
                }
        }
    }

    func requestPermissionIfNeeded() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }

    func refreshMenuExtraDisplayNames() async {
        let applications = runningMenuExtraApplications(includeRegularApplications: true)

        menuExtraDisplayCandidates = await Task.detached(priority: .userInitiated) {
            Self.scanMenuExtraDisplayCandidates(applications)
        }.value
    }

    func preparePreDividerMenuExtraCandidates() {
        let knownRegularBundles = Set(
            persistedMenuExtraAliases.values.map(\.candidateBundleIdentifier)
        )
        let applications = runningMenuExtraApplications(
            includeRegularApplications: knownRegularBundles.isEmpty,
            regularBundleIdentifiers: knownRegularBundles
        )
        menuExtraDisplayCandidates = Self.scanMenuExtraDisplayCandidates(applications)

        let metadata = menuBarWindowMetadata()
        preDividerMenuExtraCandidates.removeAll()
        menuExtraAXOwnerPIDs.removeAll()
        var cached: [CGWindowID: PreDividerMenuExtraObservation] = [:]
        var pids: [CGWindowID: pid_t] = [:]
        let highConfidencePairs = highConfidencePreDividerPairs(in: metadata)
        for (entry, match) in highConfidencePairs {
            cached[entry.windowID] = PreDividerMenuExtraObservation(
                candidate: match,
                windowName: entry.windowName,
                ownerBundleIdentifier: entry.ownerBundleIdentifier,
                ownerPID: entry.ownerPID,
                width: entry.frame.width,
                height: entry.frame.height
            )
            pids[entry.windowID] = match.processIdentifier
            persistMenuExtraAlias(match, metadata: entry)
        }
        preDividerMenuExtraCandidates = cached
        menuExtraAXOwnerPIDs = pids
    }

    /// Pairs natural WindowServer metadata only with evidence that is safe to
    /// retain: a one-to-one safe-side PID hit, a strict reciprocal frame match
    /// with an original AX identifier/description, a fixed Apple identity, or
    /// a validated persisted alias. Ambiguous hosted slots remain generic.
    private func highConfidencePreDividerPairs(
        in metadata: [WindowMetadata]
    ) -> [(WindowMetadata, MenuExtraDisplayCandidate)] {
        let orderedMetadata = metadata.sorted { $0.frame.midX < $1.frame.midX }
        let orderedCandidates = menuExtraDisplayCandidates
            .filter { $0.processIdentifier > 0 && $0.bundleIdentifier.isEmpty == false }
            .sorted { $0.frame.midX < $1.frame.midX }

        guard !orderedMetadata.isEmpty, !orderedCandidates.isEmpty else {
            return []
        }

        let safePairsByWindowID = verifiedSafeRightMenuExtraPairs(for: orderedMetadata)
        let enclosingApplicationPairsByWindowID =
            verifiedEnclosingApplicationGlyphPairs(for: orderedMetadata)
        var directSafePairs: [(metadataIndex: Int, candidateIndex: Int)] =
            orderedMetadata.indices.compactMap { metadataIndex in
                let entry = orderedMetadata[metadataIndex]
                guard let candidate = safePairsByWindowID[entry.windowID] else {
                    return nil
                }
                guard let candidateIndex = orderedCandidates.firstIndex(where: {
                    $0.processIdentifier == candidate.processIdentifier
                }) else {
                    return nil
                }
                return (metadataIndex, candidateIndex)
            }

        let rawEnclosingApplicationPairs: [(metadataIndex: Int, candidateIndex: Int)] =
            orderedMetadata.indices.compactMap { metadataIndex in
                let entry = orderedMetadata[metadataIndex]
                guard
                    let candidate = enclosingApplicationPairsByWindowID[entry.windowID],
                    let candidateIndex = orderedCandidates.firstIndex(where: {
                        $0.processIdentifier == candidate.processIdentifier &&
                            $0.bundleIdentifier == candidate.bundleIdentifier
                    })
                else {
                    return nil
                }
                return (metadataIndex, candidateIndex)
            }
        let enclosingMetadataCounts = Dictionary(
            grouping: rawEnclosingApplicationPairs,
            by: { $0.metadataIndex }
        ).mapValues(\.count)
        let enclosingCandidateCounts = Dictionary(
            grouping: rawEnclosingApplicationPairs,
            by: { $0.candidateIndex }
        ).mapValues(\.count)
        let enclosingApplicationPairs = rawEnclosingApplicationPairs.filter {
            enclosingMetadataCounts[$0.metadataIndex] == 1 &&
                enclosingCandidateCounts[$0.candidateIndex] == 1
        }

        let directCandidateCounts = Dictionary(
            grouping: directSafePairs,
            by: { $0.candidateIndex }
        ).mapValues { $0.count }
        let directMetadataCounts = Dictionary(
            grouping: directSafePairs,
            by: { $0.metadataIndex }
        ).mapValues { $0.count }
        directSafePairs.removeAll {
            directCandidateCounts[$0.candidateIndex] != 1 ||
                directMetadataCounts[$0.metadataIndex] != 1
        }
        let directMetadataIndices = Set(directSafePairs.map(\.metadataIndex))
        let directCandidateIndices = Set(directSafePairs.map(\.candidateIndex))
        var priorityAnchors: [(metadataIndex: Int, candidateIndex: Int)] =
            enclosingApplicationPairs
        var protectedMetadataIndices = directMetadataIndices.union(
            enclosingApplicationPairs.map(\.metadataIndex)
        )
        var protectedCandidateIndices = directCandidateIndices.union(
            enclosingApplicationPairs.map(\.candidateIndex)
        )

        // Known native identities are exact and must win over a weaker frame
        // coincidence. They are not part of the safe hosted PID pass.
        for metadataIndex in orderedMetadata.indices {
            let entry = orderedMetadata[metadataIndex]
            guard
                !protectedMetadataIndices.contains(metadataIndex),
                let fixedIdentity = fixedMenuExtraAccessibilityIdentity(
                    for: entry.windowName
                )
            else { continue }
            let fixedMatches = orderedCandidates.indices.filter {
                orderedCandidates[$0].accessibilityIdentity == fixedIdentity
            }
            guard
                fixedMatches.count == 1,
                let candidateIndex = fixedMatches.first,
                protectedCandidateIndices.insert(candidateIndex).inserted
            else { continue }
            priorityAnchors.append((metadataIndex, candidateIndex))
            protectedMetadataIndices.insert(metadataIndex)
        }

        // A validated persisted alias is stronger than an unpersisted frame
        // match and must be reserved before strict reciprocal matching.
        for metadataIndex in orderedMetadata.indices {
            let entry = orderedMetadata[metadataIndex]
            guard
                !protectedMetadataIndices.contains(metadataIndex),
                let alias = persistedMenuExtraAlias(for: entry)
            else { continue }
            let matches = orderedCandidates.indices.filter {
                !protectedCandidateIndices.contains($0) &&
                orderedCandidates[$0].bundleIdentifier == alias.candidateBundleIdentifier &&
                    orderedCandidates[$0].processIdentifier == alias.candidateProcessIdentifier
            }
            guard
                matches.count == 1,
                let candidateIndex = matches.first,
                protectedCandidateIndices.insert(candidateIndex).inserted
            else { continue }
            priorityAnchors.append((metadataIndex, candidateIndex))
            protectedMetadataIndices.insert(metadataIndex)
        }

        var strictAnchors: [(metadataIndex: Int, candidateIndex: Int)] = []
        for metadataIndex in orderedMetadata.indices {
            let entry = orderedMetadata[metadataIndex]
            guard !protectedMetadataIndices.contains(metadataIndex) else { continue }

            let candidates = orderedCandidates.indices.filter {
                !protectedCandidateIndices.contains($0) &&
                frameMatchesMenuExtraCandidate(
                    orderedCandidates[$0],
                    frame: entry.frame
                )
            }
            guard candidates.count == 1, let candidateIndex = candidates.first else {
                continue
            }
            let candidate = orderedCandidates[candidateIndex]
            let isSafeFrame = isFrameInAuxiliaryTopRightArea(entry.frame)
            let hitPID = accessibilityHitPID(at: entry.frame)
            if isSafeFrame {
                // A fully visible right-side item has a trustworthy system
                // hit. Never let a stale AX frame from another application
                // become an anchor in this region.
                guard
                    hitPID == candidate.processIdentifier,
                    orderedCandidates.filter({
                        $0.processIdentifier == candidate.processIdentifier
                    }).count == 1,
                    entry.windowName == "Item-0" ||
                        isPlaceholderWindowName(entry.windowName) ||
                        (friendlyDisplayName(for: candidate).map {
                            isDisplayNameCompatible($0, with: entry.windowName)
                        } ?? false)
                else { continue }
            } else if entry.windowName != "Item-0" {
                // Explicit native names (notably Setapp Main) are already
                // authoritative. A third-party candidate may not overwrite
                // one unless the live safe hit proves the same owner.
                guard hitPID == candidate.processIdentifier else { continue }
            } else {
                // Left/notched hosted slots may hit the frontmost app. They
                // may use a strict reciprocal frame match only with a durable
                // AX identity, never from a bare stale title/frame coincidence.
                guard
                    let identity = candidate.accessibilityIdentity,
                    identity.hasPrefix("identifier:") || identity.hasPrefix("description:")
                else { continue }
            }

            let reverseMatches = orderedMetadata.indices.filter {
                frameMatchesMenuExtraCandidate(
                    orderedCandidates[candidateIndex],
                    frame: orderedMetadata[$0].frame
                )
            }
            guard reverseMatches == [metadataIndex] else { continue }
            strictAnchors.append((metadataIndex, candidateIndex))
        }

        var anchors = priorityAnchors + strictAnchors

        var normalizedAnchors: [(metadataIndex: Int, candidateIndex: Int)] = []
        var usedMetadataIndices: Set<Int> = []
        var usedCandidateIndices: Set<Int> = []
        for anchor in anchors.sorted(by: { lhs, rhs in
            if lhs.metadataIndex != rhs.metadataIndex {
                return lhs.metadataIndex < rhs.metadataIndex
            }
            return lhs.candidateIndex < rhs.candidateIndex
        }) {
            guard
                usedMetadataIndices.insert(anchor.metadataIndex).inserted,
                usedCandidateIndices.insert(anchor.candidateIndex).inserted
            else { continue }
            normalizedAnchors.append(anchor)
        }
        anchors = normalizedAnchors

        var pairs: [(Int, Int)] = []
        var pairByMetadata: [Int: Int] = [:]
        var pairByCandidate: [Int: Int] = [:]
        func appendPair(_ metadataIndex: Int, _ candidateIndex: Int) {
            guard
                pairByMetadata[metadataIndex].map({ $0 == candidateIndex }) ?? true,
                pairByCandidate[candidateIndex].map({ $0 == metadataIndex }) ?? true
            else { return }
            guard pairByMetadata[metadataIndex] == nil else { return }
            pairs.append((metadataIndex, candidateIndex))
            pairByMetadata[metadataIndex] = candidateIndex
            pairByCandidate[candidateIndex] = metadataIndex
        }

        for anchor in anchors {
            appendPair(anchor.metadataIndex, anchor.candidateIndex)
        }
        for pair in directSafePairs {
            appendPair(pair.metadataIndex, pair.candidateIndex)
        }

        return pairs
            .sorted { $0.0 < $1.0 }
            .map { (orderedMetadata[$0.0], orderedCandidates[$0.1]) }
    }

    private func fixedMenuExtraAccessibilityIdentity(for windowName: String) -> String? {
        switch windowName {
        case "Bluetooth": return "identifier:com.apple.menuextra.bluetooth"
        case "Battery": return "identifier:com.apple.menuextra.battery"
        case "FocusModes": return "identifier:com.apple.menuextra.focusmode"
        case "WiFi": return "identifier:com.apple.menuextra.wifi"
        case "BentoBox-0": return "identifier:com.apple.menuextra.controlcenter"
        case "Clock": return "identifier:com.apple.menuextra.clock"
        case "Setapp Main": return "identifier:Setapp-MenuBar-Item"
        default: return nil
        }
    }

    private func isFrameInAuxiliaryTopRightArea(_ frame: CGRect) -> Bool {
        let geometries = NSScreen.screens.compactMap { screen -> (CGRect, CGRect)? in
            let displayBounds: CGRect
            if let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID {
                displayBounds = CGDisplayBounds(displayID)
            } else {
                displayBounds = screen.frame
            }
            return (screen.frame, displayBounds)
        }

        for (appFrame, displayFrame) in geometries {
            guard
                displayFrame.insetBy(dx: -2, dy: -2).contains(frame.center) ||
                    displayFrame.intersects(frame)
            else { continue }

            let xScale = appFrame.width > 0 ? displayFrame.width / appFrame.width : 1
            let yScale = appFrame.height > 0 ? displayFrame.height / appFrame.height : 1
            let safeArea: CGRect
            if let rightArea = NSScreen.screens.first(where: { $0.frame == appFrame })?.auxiliaryTopRightArea {
                let localMinX = (rightArea.minX - appFrame.minX) * xScale
                let localMaxY = (rightArea.maxY - appFrame.minY) * yScale
                safeArea = CGRect(
                    x: displayFrame.minX + localMinX,
                    y: displayFrame.minY + displayFrame.height - localMaxY,
                    width: rightArea.width * xScale,
                    height: rightArea.height * yScale
                )
            } else {
                safeArea = displayFrame
            }

            let tolerance: CGFloat = 2
            return frame.minX >= safeArea.minX - tolerance &&
                frame.maxX <= safeArea.maxX + tolerance &&
                frame.minY >= safeArea.minY - tolerance &&
                frame.maxY <= safeArea.maxY + tolerance
        }
        return false
    }

    private func runningMenuExtraApplications(
        includeRegularApplications: Bool,
        regularBundleIdentifiers: Set<String> = []
    ) -> [MenuExtraApplicationSnapshot] {
        NSWorkspace.shared.runningApplications.compactMap {
            application -> MenuExtraApplicationSnapshot? in
            guard let executableURL = application.executableURL else {
                return nil
            }

            let directBundleIdentifier = application.bundleIdentifier?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let enclosingApplication = directBundleIdentifier?.isEmpty == false
                ? nil
                : enclosingApplicationIdentity(for: executableURL)
            guard
                let bundleIdentifier = nonempty(directBundleIdentifier) ??
                    enclosingApplication?.bundleIdentifier,
                let localizedName = nonempty(
                    directBundleIdentifier?.isEmpty == false
                        ? application.localizedName
                        : enclosingApplication?.localizedName
                )
            else {
                return nil
            }

            let identityBundleURL = directBundleIdentifier?.isEmpty == false
                ? application.bundleURL
                : enclosingApplication?.bundleURL
            let isUIElement = identityBundleURL
                .flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "LSUIElement") }
                .map { ($0 as? Bool) == true || ($0 as? String) == "1" } ?? false
            guard
                isUIElement ||
                    application.activationPolicy == .accessory ||
                    (includeRegularApplications && application.activationPolicy == .regular) ||
                    regularBundleIdentifiers.contains(bundleIdentifier)
            else {
                return nil
            }

            return MenuExtraApplicationSnapshot(
                processIdentifier: application.processIdentifier,
                localizedName: localizedName,
                bundleIdentifier: bundleIdentifier,
                bundleURL: identityBundleURL,
                usesEnclosingApplicationIdentity: enclosingApplication != nil
            )
        }
    }

    private struct EnclosingApplicationIdentity {
        let bundleURL: URL
        let bundleIdentifier: String
        let localizedName: String
    }

    /// Some applications create their status item from a standalone helper
    /// executable inside the product bundle. LaunchServices exposes that
    /// helper as an accessory process with no bundle identifier, even though
    /// its executable still has an unambiguous owning `.app` on disk.
    private func enclosingApplicationIdentity(
        for executableURL: URL
    ) -> EnclosingApplicationIdentity? {
        var cursor = executableURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var outermostApplicationURL: URL?

        while cursor.path != "/" {
            if cursor.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                outermostApplicationURL = cursor
            }
            cursor.deleteLastPathComponent()
        }

        guard
            let bundleURL = outermostApplicationURL,
            let bundle = Bundle(url: bundleURL),
            let bundleIdentifier = nonempty(bundle.bundleIdentifier)
        else {
            return nil
        }

        let localizedName = nonempty(
            bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        ) ?? nonempty(
            bundle.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String
        ) ?? nonempty(bundleURL.deletingPathExtension().lastPathComponent)

        guard let localizedName else { return nil }
        return EnclosingApplicationIdentity(
            bundleURL: bundleURL,
            bundleIdentifier: bundleIdentifier,
            localizedName: localizedName
        )
    }

    private func nonempty(_ value: String?) -> String? {
        guard let normalized = value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !normalized.isEmpty
        else {
            return nil
        }
        return normalized
    }

    private func rememberSessionGlyph(_ image: NSImage, for item: CapturedMenuBarItem) {
        guard item.windowName != "Clock" else { return }
        if let existing = sessionGlyphImages[item.id],
           existing.matches(item),
           shouldKeepHigherResolution(
               existing.image,
               over: image,
               for: item
           ) {
            return
        }
        sessionGlyphImages[item.id] = SessionGlyphImage(
            image: image,
            stableIdentity: item.stableIdentity,
            windowName: item.windowName,
            ownerBundleIdentifier: item.ownerBundleIdentifier,
            ownerPID: item.ownerPID,
            width: item.originalFrame.width,
            height: item.originalFrame.height
        )
    }

    private func sessionGlyphImage(for item: CapturedMenuBarItem) -> NSImage? {
        guard
            let cached = sessionGlyphImages[item.id],
            cached.matches(item)
        else { return nil }
        return cached.image
    }

    func captureVisibleImages(
        for discoveredItems: [CapturedMenuBarItem],
        preservingImages: [String: NSImage] = [:]
    ) -> [CapturedMenuBarItem] {
        let canCapture = CGPreflightScreenCaptureAccess()
        let uniqueAliasKeys = uniqueGlyphAliasKeys(for: discoveredItems)
        let result = discoveredItems.map { item in
            let liveImage: NSImage?
            if item.windowName == "Clock" {
                liveImage = templateSymbol("clock", description: "Clock")
            } else {
                let candidate = canCapture
                    ? privateCapture(windowID: item.id, size: item.originalFrame.size)
                    : nil
                liveImage = candidate.flatMap { hasVisibleContent($0) ? $0 : nil }
            }
            if let liveImage, item.windowName != "Clock" {
                rememberSessionGlyph(liveImage, for: item)
                persistNativeGlyph(
                    liveImage,
                    for: item,
                    aliasKey: uniqueAliasKeys.contains(glyphAliasKey(for: item))
                        ? glyphAliasKey(for: item)
                        : nil
                )
            }
            let sessionImage = sessionGlyphImage(for: item)
            let image = preferredGlyphImage(
                fresh: liveImage,
                fallbacks: [
                    sessionImage,
                    preservingImages[item.stableIdentity],
                    persistedNativeGlyph(
                        for: item,
                        uniqueAliasKeys: uniqueAliasKeys
                    )
                ],
                for: item
            )

            let resolvedName = nativeGlyphBackfilledDisplayName(
                for: item,
                image: image
            ) ?? item.name
            if resolvedName != item.name {
                rememberConfirmedDisplayName(
                    resolvedName,
                    for: item.stableIdentity
                )
            }

            return CapturedMenuBarItem(
                id: item.id,
                stableIdentity: item.stableIdentity,
                name: resolvedName,
                windowName: item.windowName,
                ownerName: item.ownerName,
                ownerBundleIdentifier: item.ownerBundleIdentifier,
                ownerPID: item.ownerPID,
                originalFrame: item.originalFrame,
                image: image,
                isCollected: item.isCollected
            )
        }
        let completedResult = backfillingTrustedGlyphAliases(
            in: result,
            trustedAliasKeys: uniqueAliasKeys
        )
        flushGlyphDictionariesIfNeeded()
        return completedResult
    }

    func cacheVisibleStableIdentities() {
        // Installing/removing a status item can take a few WindowServer
        // turns to reflow the native bar. Pump those turns while the divider
        // is still at its one-point length, before the first collapse.
        let deadline = Date().addingTimeInterval(0.12)
        repeat {
            let metadata = menuBarWindowMetadata()
            let axMetadata = metadata.filter {
                $0.accessibilityIdentity != nil ||
                    (preDividerMenuExtraCandidates[$0.windowID]?.matches($0) == true &&
                        preDividerMenuExtraCandidates[$0.windowID].flatMap {
                            durableCandidateAccessibilityIdentity($0.candidate)
                        } != nil)
            }
            let baseCounts = Dictionary(
                grouping: axMetadata,
                by: { uncachedStableIdentityBase(for: $0) }
            ).mapValues(\.count)

            for item in axMetadata {
                let identity = uncachedStableIdentityBase(for: item)
                guard baseCounts[identity, default: 0] == 1 else { continue }
                if let existing = sessionIdentityCache[item.windowID], existing.matches(item) {
                    continue
                }
                sessionIdentityCache[item.windowID] = StableIdentityCacheEntry(
                    identity: identity,
                    windowName: item.windowName,
                    ownerBundleIdentifier: item.ownerBundleIdentifier,
                    ownerPID: item.ownerPID,
                    width: item.frame.width,
                    height: item.frame.height
                )
            }

            if Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.015))
            }
        } while Date() < deadline
    }

    /// Resolve persisted identities before the first collapse. A descriptor
    /// with no live candidate means the owning menu-extra is absent for this
    /// launch; a live descriptor that cannot resolve to the exact saved AX
    /// identity is unsafe and must not trigger speculative movement.
    @discardableResult
    func cacheVisibleStableIdentities(expectedIdentities: Set<String>) -> Set<String>? {
        let deadline = Date().addingTimeInterval(0.4)
        let absentGrace: TimeInterval = 0.22
        var previousSignatures: [String: String]?
        var previousStableSignatures: [String: String]?
        var absentSince: [String: Date] = [:]

        repeat {
            let observations = savedIdentityObservations(
                expectedIdentities: expectedIdentities,
                metadata: menuBarWindowMetadata()
            )
            let signatures = observations.mapValues(\.signature)
            let stableSignatures = observations.mapValues(\.stableSignature)
            let now = Date()

            for identity in expectedIdentities {
                if observations[identity]?.resolution == .absent {
                    absentSince[identity] = absentSince[identity] ?? now
                } else {
                    absentSince.removeValue(forKey: identity)
                }
            }

            // The full signature keeps transient candidate/frame changes
            // visible to stabilization. Native reflow legitimately changes
            // x/y while an item keeps the same WindowID, owner/window tuple,
            // native size, and AX identity, so the stable signature allows
            // that positional motion after two exact identity observations.
            let sameAsPrevious = signatures == previousSignatures
            let sameStableObservation = stableSignatures == previousStableSignatures
            let hasAmbiguousIdentity = observations.values.contains {
                $0.resolution == .ambiguous
            }
            let absentGraceSatisfied = absentSince.values.allSatisfy {
                now.timeIntervalSince($0) >= absentGrace
            }

            if (sameAsPrevious || sameStableObservation),
               !hasAmbiguousIdentity,
               absentGraceSatisfied {
                let presentEntries = observations.compactMap { identity, observation -> (CGWindowID, StableIdentityCacheEntry)? in
                    guard observation.resolution == .present,
                          let windowID = observation.windowID,
                          let entry = observation.entry
                    else {
                        return nil
                    }
                    return (windowID, entry)
                }
                guard Set(presentEntries.map(\.0)).count == presentEntries.count else {
                    sessionIdentityCache.removeAll()
                    return nil
                }

                sessionIdentityCache = Dictionary(
                    uniqueKeysWithValues: presentEntries
                )
                return Set(
                    observations.compactMap { identity, observation in
                        observation.resolution == .present ? identity : nil
                    }
                )
            }

            previousSignatures = signatures
            previousStableSignatures = stableSignatures
            if Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.015))
            }
        } while Date() < deadline

        sessionIdentityCache.removeAll()
        return nil
    }

    private func savedIdentityObservations(
        expectedIdentities: Set<String>,
        metadata: [WindowMetadata]
    ) -> [String: SavedIdentityCacheObservation] {
        Dictionary(uniqueKeysWithValues: expectedIdentities.map { identity in
            guard let descriptor = savedIdentityDescriptor(for: identity) else {
                return (
                    identity,
                    SavedIdentityCacheObservation(
                        resolution: .ambiguous,
                        windowID: nil,
                        entry: nil,
                        signature: "ambiguous|invalid=\(identity)",
                        stableSignature: "ambiguous|invalid=\(identity)"
                    )
                )
            }

            let descriptorCandidates = metadata.filter {
                $0.ownerBundleIdentifier == descriptor.ownerBundleIdentifier &&
                    $0.windowName == descriptor.windowName
            }
            guard !descriptorCandidates.isEmpty else {
                return (
                    identity,
                    SavedIdentityCacheObservation(
                        resolution: .absent,
                        windowID: nil,
                        entry: nil,
                        signature: "absent|owner=\(descriptor.ownerBundleIdentifier)|window=\(descriptor.windowName)",
                        stableSignature: "absent|owner=\(descriptor.ownerBundleIdentifier)|window=\(descriptor.windowName)"
                    )
                )
            }

            // The system-wide hit-test cannot return an AX identity for a
            // status item behind the notch. The owning application's
            // kAXExtrasMenuBar tree still exposes that child, so use only a
            // unique bounded slot/identity match to bridge the saved identity.
            let candidateMatches = descriptorCandidates.flatMap { candidate -> [(WindowMetadata, MenuExtraDisplayCandidate)] in
                let matches = menuExtraDisplayCandidates.filter {
                    frameMatchesMenuExtraCandidate($0, frame: candidate.frame) &&
                        durableCandidateAccessibilityIdentity($0) == descriptor.accessibilityIdentity
                }
                return matches.map { (candidate, $0) }
            }
            if candidateMatches.count == 1,
               let (candidate, menuExtraCandidate) = candidateMatches.first {
                menuExtraAXOwnerPIDs[candidate.windowID] = menuExtraCandidate.processIdentifier
                let entry = StableIdentityCacheEntry(
                    identity: identity,
                    windowName: candidate.windowName,
                    ownerBundleIdentifier: candidate.ownerBundleIdentifier,
                    ownerPID: candidate.ownerPID,
                    width: candidate.frame.width,
                    height: candidate.frame.height
                )
                return (
                    identity,
                    SavedIdentityCacheObservation(
                        resolution: .present,
                        windowID: candidate.windowID,
                        entry: entry,
                        signature: "present|ax-candidate=\(windowMetadataSignature(candidate))|pid=\(menuExtraCandidate.processIdentifier)",
                        stableSignature: "present|ax-candidate=\(windowMetadataStableSignature(candidate))|pid=\(menuExtraCandidate.processIdentifier)"
                    )
                )
            }

            let preDividerMatches = descriptorCandidates.compactMap {
                candidate -> (WindowMetadata, MenuExtraDisplayCandidate)? in
                guard
                    let observation = preDividerMenuExtraCandidates[candidate.windowID],
                    observation.matches(candidate),
                    durableCandidateAccessibilityIdentity(observation.candidate) == descriptor.accessibilityIdentity
                else { return nil }
                return (candidate, observation.candidate)
            }
            if preDividerMatches.count == 1,
               let (candidate, menuExtraCandidate) = preDividerMatches.first {
                menuExtraAXOwnerPIDs[candidate.windowID] = menuExtraCandidate.processIdentifier
                let entry = StableIdentityCacheEntry(
                    identity: identity,
                    windowName: candidate.windowName,
                    ownerBundleIdentifier: candidate.ownerBundleIdentifier,
                    ownerPID: candidate.ownerPID,
                    width: candidate.frame.width,
                    height: candidate.frame.height
                )
                return (
                    identity,
                    SavedIdentityCacheObservation(
                        resolution: .present,
                        windowID: candidate.windowID,
                        entry: entry,
                        signature: "present|pre-divider-ax=\(windowMetadataSignature(candidate))|pid=\(menuExtraCandidate.processIdentifier)",
                        stableSignature: "present|pre-divider-ax=\(windowMetadataStableSignature(candidate))|pid=\(menuExtraCandidate.processIdentifier)"
                    )
                )
            }

            // A divider/control reflow can temporarily remove the AX
            // attribute from a still-live status window. Reuse the session
            // identity only when its owner/window/size tuple is unique; the
            // same-name, same-size case remains deliberately ambiguous.
            let cachedCandidates = descriptorCandidates.compactMap {
                candidate -> (CGWindowID, StableIdentityCacheEntry, WindowMetadata)? in
                guard
                    let cached = sessionIdentityCache[candidate.windowID],
                    cached.identity == identity,
                    cached.matches(candidate)
                else {
                    return nil
                }
                return (candidate.windowID, cached, candidate)
            }
            if cachedCandidates.count == 1,
               let cached = cachedCandidates.first,
               cached.1.identity == identity {
                let entry = StableIdentityCacheEntry(
                    identity: identity,
                    windowName: cached.1.windowName,
                    ownerBundleIdentifier: cached.1.ownerBundleIdentifier,
                    ownerPID: cached.1.ownerPID,
                    width: cached.1.width,
                    height: cached.1.height
                )
                return (
                    identity,
                    SavedIdentityCacheObservation(
                        resolution: .present,
                        windowID: cached.2.windowID,
                        entry: entry,
                        signature: "present|cached=\(windowMetadataSignature(cached.2))",
                        stableSignature: "present|cached=\(windowMetadataStableSignature(cached.2))"
                    )
                )
            }

            let exactCandidates = descriptorCandidates.filter {
                uncachedStableIdentityBase(for: $0) == identity
            }
            guard exactCandidates.count == 1, let candidate = exactCandidates.first else {
                return (
                    identity,
                    SavedIdentityCacheObservation(
                        resolution: .ambiguous,
                        windowID: nil,
                        entry: nil,
                        signature: "ambiguous|owner=\(descriptor.ownerBundleIdentifier)|window=\(descriptor.windowName)|candidates=\(descriptorCandidates.map(windowMetadataSignature).sorted().joined(separator: ";"))",
                        stableSignature: "ambiguous|owner=\(descriptor.ownerBundleIdentifier)|window=\(descriptor.windowName)|candidates=\(descriptorCandidates.map(windowMetadataSignature).sorted().joined(separator: ";"))"
                    )
                )
            }

            let entry = StableIdentityCacheEntry(
                identity: identity,
                windowName: candidate.windowName,
                ownerBundleIdentifier: candidate.ownerBundleIdentifier,
                ownerPID: candidate.ownerPID,
                width: candidate.frame.width,
                height: candidate.frame.height
            )
            return (
                identity,
                SavedIdentityCacheObservation(
                    resolution: .present,
                    windowID: candidate.windowID,
                    entry: entry,
                    signature: "present|saved=\(identity)|candidate=\(windowMetadataSignature(candidate))",
                    stableSignature: "present|saved=\(identity)|candidate=\(windowMetadataStableSignature(candidate))"
                )
            )
        })
    }

    private func windowMetadataSignature(_ metadata: WindowMetadata) -> String {
        let accessibilityIdentity = metadata.accessibilityIdentity ?? "-"
        return [
            String(metadata.windowID),
            metadata.ownerBundleIdentifier,
            metadata.windowName,
            String(metadata.ownerPID),
            String(format: "%.1f,%.1f,%.1f,%.1f", metadata.frame.minX, metadata.frame.minY, metadata.frame.width, metadata.frame.height),
            accessibilityIdentity
        ].joined(separator: "|")
    }

    private func windowMetadataStableSignature(_ metadata: WindowMetadata) -> String {
        let accessibilityIdentity = metadata.accessibilityIdentity ?? "-"
        return [
            String(metadata.windowID),
            metadata.ownerBundleIdentifier,
            metadata.windowName,
            String(metadata.ownerPID),
            String(format: "%.1f,%.1f", metadata.frame.width, metadata.frame.height),
            accessibilityIdentity
        ].joined(separator: "|")
    }

    private func savedIdentityDescriptor(for identity: String) -> SavedIdentityDescriptor? {
        guard
            let windowMarker = identity.range(of: "|window="),
            let axMarker = identity.range(
                of: "|ax=",
                range: windowMarker.upperBound..<identity.endIndex
            )
        else {
            return nil
        }

        let ownerBundleIdentifier = String(identity[..<windowMarker.lowerBound])
        let windowName = String(identity[windowMarker.upperBound..<axMarker.lowerBound])
        let accessibilityIdentity = String(identity[axMarker.upperBound...])
        guard !ownerBundleIdentifier.isEmpty, !windowName.isEmpty else {
            return nil
        }
        return SavedIdentityDescriptor(
            ownerBundleIdentifier: ownerBundleIdentifier,
            windowName: windowName,
            accessibilityIdentity: accessibilityIdentity
        )
    }

    func discoverMenuBarItems() -> [CapturedMenuBarItem] {
        discoveredMenuBarItems(from: menuBarWindowMetadata())
    }

    /// WindowServer can publish status-item replicas and our per-display
    /// control/divider anchors on adjacent frames. A single read may therefore
    /// contain both displays even though the following read is already clean.
    /// Refresh callers use this bounded sampler so only two consecutive,
    /// complete primary-display item sets are allowed into the UI.
    func discoverStableMenuBarItems(
        maximumAttempts: Int = 8
    ) async -> [CapturedMenuBarItem]? {
        let attempts = max(maximumAttempts, 2)
        var previousSignature: [String]?

        for attempt in 0..<attempts {
            let snapshot = menuBarMetadataSnapshot()
            if snapshot.hasCompleteReplicaCoverage {
                let items = discoveredMenuBarItems(from: snapshot.metadata)
                let signature = items.map {
                    "\($0.id)|\($0.ownerBundleIdentifier)|\($0.windowName)"
                }.sorted()
                if signature == previousSignature {
                    return items
                }
                previousSignature = signature
            } else {
                previousSignature = nil
            }

            if attempt + 1 < attempts {
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        return nil
    }

    private func discoveredMenuBarItems(
        from sourceMetadata: [WindowMetadata]
    ) -> [CapturedMenuBarItem] {
        let metadata = sourceMetadata.sorted {
            if $0.frame.minX != $1.frame.minX {
                return $0.frame.minX < $1.frame.minX
            }
            if $0.windowName != $1.windowName {
                return $0.windowName < $1.windowName
            }
            return $0.ownerBundleIdentifier < $1.ownerBundleIdentifier
        }
        currentDuplicateApplicationNamePairs =
            verifiedDuplicateApplicationNamePairs(for: metadata)
        persistSafeRightMenuExtraAssociations(for: metadata)
        refreshMenuExtraAXOwnerPIDs(for: metadata)
        let baseCounts = Dictionary(
            grouping: metadata,
            by: { stableIdentityBase(for: $0) }
        ).mapValues(\.count)
        let sizedCounts = Dictionary(
            grouping: metadata,
            by: { stableIdentitySizeBase(for: $0) }
        ).mapValues(\.count)
        var occurrences: [String: Int] = [:]

        let result = metadata
            .map { metadata in
                let base = stableIdentityBase(for: metadata)
                let sizeBase = stableIdentitySizeBase(for: metadata)
                let identity: String
                if baseCounts[base, default: 0] == 1 {
                    identity = base
                } else {
                    let occurrence = occurrences[sizeBase, default: 0]
                    occurrences[sizeBase] = occurrence + 1
                    if sizedCounts[sizeBase, default: 0] == 1 {
                        identity = sizeBase
                    } else {
                        identity = "\(sizeBase)|slot=\(occurrence)"
                    }
                }

                return CapturedMenuBarItem(
                    id: metadata.windowID,
                    stableIdentity: identity,
                    name: displayName(for: metadata, stableIdentity: identity),
                    windowName: metadata.windowName,
                    ownerName: metadata.ownerName,
                    ownerBundleIdentifier: metadata.ownerBundleIdentifier,
                    ownerPID: metadata.ownerPID,
                    originalFrame: metadata.frame,
                    image: nil,
                    isCollected: isOutsideVisibleScreens(metadata.frame)
                )
            }
            .sorted { $0.originalFrame.minX > $1.originalFrame.minX }
        return result
    }

    private func persistSafeRightMenuExtraAssociations(
        for metadata: [WindowMetadata]
    ) {
        let pairs = verifiedSafeRightMenuExtraPairs(for: metadata)
        for entry in metadata {
            guard let candidate = pairs[entry.windowID] else { continue }
            persistMenuExtraAlias(candidate, metadata: entry)
        }
    }

    /// Resolve safe-side hosted items as a batch. A PID must identify exactly
    /// one current AX menu-extra candidate, and each candidate may be paired
    /// with exactly one WindowServer slot in this pass. This reverse check is
    /// important because adjacent hosted slots can otherwise share a stale
    /// safe-side hit and persist the same name twice.
    private func verifiedSafeRightMenuExtraPairs(
        for metadata: [WindowMetadata]
    ) -> [CGWindowID: MenuExtraDisplayCandidate] {
        let candidates = menuExtraDisplayCandidates.filter {
            $0.processIdentifier > 0 && !$0.bundleIdentifier.isEmpty
        }
        guard !candidates.isEmpty else { return [:] }

        var rawPairs: [(metadataIndex: Int, candidateIndex: Int)] = []
        for (metadataIndex, entry) in metadata.enumerated() {
            guard
                fixedMenuExtraAccessibilityIdentity(for: entry.windowName) == nil,
                isFrameInAuxiliaryTopRightArea(entry.frame),
                let hitPID = accessibilityHitPID(at: entry.frame)
            else { continue }

            let candidateIndices = candidates.indices.filter {
                candidates[$0].processIdentifier == hitPID
            }
            guard candidateIndices.count == 1, let candidateIndex = candidateIndices.first else {
                continue
            }

            let candidate = candidates[candidateIndex]
            guard
                entry.windowName == "Item-0" ||
                    isPlaceholderWindowName(entry.windowName) ||
                    (friendlyDisplayName(for: candidate).map {
                        isDisplayNameCompatible($0, with: entry.windowName)
                    } ?? false)
            else { continue }
            rawPairs.append((metadataIndex, candidateIndex))
        }

        let metadataCounts = Dictionary(
            grouping: rawPairs,
            by: { $0.metadataIndex }
        ).mapValues(\.count)
        let candidateCounts = Dictionary(
            grouping: rawPairs,
            by: { $0.candidateIndex }
        ).mapValues(\.count)

        return rawPairs.reduce(into: [:]) { result, pair in
            guard
                metadataCounts[pair.metadataIndex] == 1,
                candidateCounts[pair.candidateIndex] == 1
            else { return }
            result[metadata[pair.metadataIndex].windowID] = candidates[pair.candidateIndex]
        }
    }

    /// Electron-style applications can run two independent copies from the
    /// same bundle (for example a normal ChatGPT process and an injected test
    /// process). Their menu-extra nodes may expose no identifier, title, or
    /// description, so a bundle-only durable identity would merge the two.
    ///
    /// Naming does not need that unsafe persistence. When every duplicate
    /// process contributes exactly one AX menu extra, every AX frame has one
    /// reciprocal WindowServer host, and every copy reports the same bundle,
    /// bundle URL, and friendly application name, retain only a session-local
    /// name/PID association. Layout identity deliberately remains generic.
    private func verifiedDuplicateApplicationNamePairs(
        for metadata: [WindowMetadata]
    ) -> [CGWindowID: MenuExtraDisplayCandidate] {
        let candidates = menuExtraDisplayCandidates.filter {
            $0.processIdentifier > 0 && !$0.bundleIdentifier.isEmpty
        }
        guard candidates.count >= 2 else { return [:] }

        let candidateIndicesByBundle = Dictionary(
            grouping: candidates.indices,
            by: { candidates[$0].bundleIdentifier }
        )
        var result: [CGWindowID: MenuExtraDisplayCandidate] = [:]

        for (bundleIdentifier, candidateIndices) in candidateIndicesByBundle {
            guard candidateIndices.count >= 2 else { continue }

            let processIdentifiers = Set(
                candidateIndices.map { candidates[$0].processIdentifier }
            )
            guard processIdentifiers.count == candidateIndices.count else {
                // Multiple items from one process need a real AX identity;
                // this path is only for duplicate application instances.
                continue
            }

            let names = candidateIndices.compactMap {
                friendlyDisplayName(for: candidates[$0])
            }
            guard names.count == candidateIndices.count,
                  Set(names).count == 1,
                  names.first.map(Self.isMeaningfulDisplayName) == true
            else { continue }

            let resolvedBundlePaths = candidateIndices.compactMap {
                candidates[$0].bundleURL?
                    .resolvingSymlinksInPath()
                    .standardizedFileURL.path
            }
            guard resolvedBundlePaths.count == candidateIndices.count,
                  Set(resolvedBundlePaths).count == 1,
                  candidateIndices.allSatisfy({ index in
                      let candidate = candidates[index]
                      guard
                          let application = NSRunningApplication(
                              processIdentifier: candidate.processIdentifier
                          ),
                          !application.isTerminated,
                          application.bundleIdentifier == bundleIdentifier
                      else { return false }
                      return candidates.filter {
                          $0.processIdentifier == candidate.processIdentifier
                      }.count == 1
                  })
            else { continue }

            var groupPairs: [(metadataIndex: Int, candidateIndex: Int)] = []
            var groupIsComplete = true
            for candidateIndex in candidateIndices {
                let matchingMetadataIndices = metadata.indices.filter {
                    frameMatchesMenuExtraCandidate(
                        candidates[candidateIndex],
                        frame: metadata[$0].frame
                    )
                }
                guard matchingMetadataIndices.count == 1,
                      let metadataIndex = matchingMetadataIndices.first,
                      fixedMenuExtraAccessibilityIdentity(
                          for: metadata[metadataIndex].windowName
                      ) == nil,
                      isPlaceholderWindowName(metadata[metadataIndex].windowName)
                else {
                    groupIsComplete = false
                    break
                }

                // Count every live candidate, not only this bundle. An
                // overlapping third-party AX child makes the label ambiguous.
                let matchingCandidateIndices = candidates.indices.filter {
                    frameMatchesMenuExtraCandidate(
                        candidates[$0],
                        frame: metadata[metadataIndex].frame
                    )
                }
                guard matchingCandidateIndices == [candidateIndex] else {
                    groupIsComplete = false
                    break
                }
                groupPairs.append((metadataIndex, candidateIndex))
            }

            guard groupIsComplete,
                  groupPairs.count == candidateIndices.count,
                  Set(groupPairs.map(\.metadataIndex)).count == groupPairs.count
            else { continue }

            for pair in groupPairs {
                result[metadata[pair.metadataIndex].windowID] =
                    candidates[pair.candidateIndex]
            }
        }

        return result
    }

    /// A small class of applications creates its status item from a bare
    /// executable inside the enclosing `.app`. Such helpers have no
    /// LaunchServices bundle identifier and may expose no useful AX text at
    /// all. When the enclosing bundle ships the exact menu-bar artwork, use
    /// that artwork as an additional one-to-one proof. This is deliberately
    /// global: if the same glyph appears in two hosted slots, neither slot is
    /// associated.
    private func verifiedEnclosingApplicationGlyphPairs(
        for metadata: [WindowMetadata]
    ) -> [CGWindowID: MenuExtraDisplayCandidate] {
        currentEnclosingApplicationGlyphPairs = [:]
        let candidates = menuExtraDisplayCandidates.filter { candidate in
            candidate.usesEnclosingApplicationIdentity &&
                candidate.accessibilityIdentity == nil &&
                candidate.bundleURL != nil &&
                menuExtraDisplayCandidates.filter {
                    $0.processIdentifier == candidate.processIdentifier
                }.count == 1 &&
                menuExtraDisplayCandidates.filter {
                    $0.bundleIdentifier == candidate.bundleIdentifier
                }.count == 1
        }
        guard !candidates.isEmpty else { return [:] }

        let hostedMetadata = metadata.filter {
            fixedMenuExtraAccessibilityIdentity(for: $0.windowName) == nil &&
                isPlaceholderWindowName($0.windowName)
        }
        guard !hostedMetadata.isEmpty else { return [:] }

        var liveMasks: [CGWindowID: NormalizedGlyphMask] = [:]
        for entry in hostedMetadata {
            guard
                let image = privateCapture(
                    windowID: entry.windowID,
                    size: entry.frame.size
                ),
                let mask = normalizedGlyphMask(image)
            else { continue }
            liveMasks[entry.windowID] = mask
        }
        guard !liveMasks.isEmpty else { return [:] }

        var edges: [(metadataIndex: Int, candidateIndex: Int)] = []
        for (candidateIndex, candidate) in candidates.enumerated() {
            guard let assetMasks = enclosingApplicationMenuBarGlyphMasks(
                for: candidate
            ), !assetMasks.isEmpty else { continue }

            for (metadataIndex, entry) in hostedMetadata.enumerated() {
                guard let liveMask = liveMasks[entry.windowID] else { continue }
                if assetMasks.contains(where: {
                    glyphMasksMatch($0, liveMask)
                }) {
                    edges.append((metadataIndex, candidateIndex))
                }
            }
        }

        let metadataCounts = Dictionary(
            grouping: edges,
            by: { $0.metadataIndex }
        ).mapValues(\.count)
        let candidateCounts = Dictionary(
            grouping: edges,
            by: { $0.candidateIndex }
        ).mapValues(\.count)

        let result: [CGWindowID: MenuExtraDisplayCandidate] = edges.reduce(
            into: [:]
        ) { result, edge in
            guard
                metadataCounts[edge.metadataIndex] == 1,
                candidateCounts[edge.candidateIndex] == 1
            else { return }
            result[hostedMetadata[edge.metadataIndex].windowID] =
                candidates[edge.candidateIndex]
        }
        currentEnclosingApplicationGlyphPairs = result
        return result
    }

    private struct NormalizedGlyphMask {
        let samples: [Float]
    }

    private func enclosingApplicationMenuBarGlyphMasks(
        for candidate: MenuExtraDisplayCandidate
    ) -> [NormalizedGlyphMask]? {
        guard
            candidate.usesEnclosingApplicationIdentity,
            let bundleURL = candidate.bundleURL,
            let bundle = Bundle(url: bundleURL)
        else { return nil }

        // `MenuBarIcon` is the conventional asset name used by the known
        // standalone-helper implementation. The additional names cover the
        // same convention without scanning arbitrary bundle artwork.
        let resourceNames = [
            "MenuBarIcon",
            "StatusBarIcon",
            "StatusItemIcon",
            "TrayIcon"
        ]
        let masks = resourceNames.compactMap { resourceName -> NormalizedGlyphMask? in
            guard let image = bundle.image(
                forResource: NSImage.Name(resourceName)
            ) else { return nil }
            return normalizedGlyphMask(image)
        }
        return masks.isEmpty ? nil : masks
    }

    private func normalizedGlyphMask(_ image: NSImage) -> NormalizedGlyphMask? {
        let side = 64
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let renderWidth = max(Int(ceil(image.size.width * 2)), 2)
        let renderHeight = max(Int(ceil(image.size.height * 2)), 2)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: renderWidth,
            pixelsHigh: renderHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bitmapFormat: [],
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return nil
        }
        bitmap.size = image.size

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(
            in: NSRect(origin: .zero, size: image.size),
            from: NSRect(origin: .zero, size: image.size),
            operation: .copy,
            fraction: 1
        )
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        let cornerCoordinates = [
            (0, 0),
            (bitmap.pixelsWide - 1, 0),
            (0, bitmap.pixelsHigh - 1),
            (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)
        ]
        let cornerColors = cornerCoordinates.compactMap { x, y in
            bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
        }
        guard !cornerColors.isEmpty else { return nil }
        let backgroundAlpha = cornerColors.reduce(CGFloat.zero) {
            $0 + $1.alphaComponent
        } / CGFloat(cornerColors.count)
        // Only transparent template artwork is eligible. An opaque asset or
        // status-window background does not provide a polarity-independent
        // silhouette, so fail closed instead of comparing colors or themes.
        guard backgroundAlpha < 0.08 else { return nil }

        func foregroundStrength(x: Int, y: Int) -> CGFloat {
            guard let color = bitmap.colorAt(x: x, y: y)?
                .usingColorSpace(.deviceRGB) else { return 0 }
            return max(color.alphaComponent - backgroundAlpha, 0)
        }

        var minX = bitmap.pixelsWide
        var maxX = -1
        var minY = bitmap.pixelsHigh
        var maxY = -1
        var visiblePixelCount = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                if foregroundStrength(x: x, y: y) > 0.02 {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                    visiblePixelCount += 1
                }
            }
        }
        guard
            visiblePixelCount >= 12,
            maxX >= minX,
            maxY >= minY
        else { return nil }

        let sourceWidth = maxX - minX + 1
        let sourceHeight = maxY - minY + 1
        var samples = [Float](repeating: 0, count: side * side)
        for y in 0..<side {
            let sourceY = min(
                minY + Int((CGFloat(y) + 0.5) * CGFloat(sourceHeight) / CGFloat(side)),
                maxY
            )
            for x in 0..<side {
                let sourceX = min(
                    minX + Int((CGFloat(x) + 0.5) * CGFloat(sourceWidth) / CGFloat(side)),
                    maxX
                )
                samples[y * side + x] = Float(
                    foregroundStrength(x: sourceX, y: sourceY)
                )
            }
        }
        return NormalizedGlyphMask(samples: samples)
    }

    private func glyphMasksMatch(
        _ lhs: NormalizedGlyphMask,
        _ rhs: NormalizedGlyphMask
    ) -> Bool {
        let metrics = glyphMaskMetrics(lhs, rhs)
        return metrics.cosine >= 0.985 && metrics.difference <= 0.09
    }

    private func glyphMaskMetrics(
        _ lhs: NormalizedGlyphMask,
        _ rhs: NormalizedGlyphMask
    ) -> (cosine: Float, difference: Float) {
        guard lhs.samples.count == rhs.samples.count, !lhs.samples.isEmpty else {
            return (0, 1)
        }

        var dot: Float = 0
        var lhsSquare: Float = 0
        var rhsSquare: Float = 0
        var absoluteDifference: Float = 0
        for index in lhs.samples.indices {
            let lhsValue = lhs.samples[index]
            let rhsValue = rhs.samples[index]
            dot += lhsValue * rhsValue
            lhsSquare += lhsValue * lhsValue
            rhsSquare += rhsValue * rhsValue
            absoluteDifference += abs(lhsValue - rhsValue)
        }
        guard lhsSquare > 0, rhsSquare > 0 else { return (0, 1) }
        let cosineSimilarity = dot / sqrt(lhsSquare * rhsSquare)
        let meanAbsoluteDifference = absoluteDifference / Float(lhs.samples.count)
        return (cosineSimilarity, meanAbsoluteDifference)
    }

    func captureImages(
        for discoveredItems: [CapturedMenuBarItem],
        preservingImages: [String: NSImage] = [:]
    ) async throws -> [CapturedMenuBarItem] {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureError.permissionRequired }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        let windows = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
        let uniqueAliasKeys = uniqueGlyphAliasKeys(for: discoveredItems)

        var result: [CapturedMenuBarItem] = []
        for item in discoveredItems {
            var image: NSImage?
            if item.windowName == "Clock" {
                // The live clock capture contains tiny time text that is not
                // legible at card scale. Keep the stable template glyph.
                image = templateSymbol("clock", description: "Clock")
            } else {
                if let window = windows[item.id] {
                    image = try? await capture(window: window, size: item.originalFrame.size)
                }
                if let candidate = image, !hasVisibleContent(candidate) {
                    image = nil
                }
                if image == nil {
                    image = privateCapture(windowID: item.id, size: item.originalFrame.size)
                    if let candidate = image, !hasVisibleContent(candidate) {
                        image = nil
                    }
                }
            }
            let freshImage = image
            let sessionImage = sessionGlyphImage(for: item)
            if freshImage == nil, let sessionImage {
                image = sessionImage
                if item.windowName != "Clock" {
                    persistNativeGlyph(
                        sessionImage,
                        for: item,
                        aliasKey: uniqueAliasKeys.contains(glyphAliasKey(for: item))
                            ? glyphAliasKey(for: item)
                            : nil
                    )
                }
            }
            if let image, item.windowName != "Clock" {
                rememberSessionGlyph(image, for: item)
                persistNativeGlyph(
                    image,
                    for: item,
                    aliasKey: uniqueAliasKeys.contains(glyphAliasKey(for: item))
                        ? glyphAliasKey(for: item)
                        : nil
                )
            }

            let preservingImage = preservingImages[item.stableIdentity]
            let persistedImage = persistedNativeGlyph(
                for: item,
                uniqueAliasKeys: uniqueAliasKeys
            )
            let finalImage = preferredGlyphImage(
                fresh: freshImage,
                fallbacks: [sessionImage, preservingImage, persistedImage],
                for: item
            )

            let resolvedName = nativeGlyphBackfilledDisplayName(
                for: item,
                image: finalImage
            ) ?? item.name
            if resolvedName != item.name {
                rememberConfirmedDisplayName(
                    resolvedName,
                    for: item.stableIdentity
                )
            }

            result.append(CapturedMenuBarItem(
                id: item.id,
                stableIdentity: item.stableIdentity,
                name: resolvedName,
                windowName: item.windowName,
                ownerName: item.ownerName,
                ownerBundleIdentifier: item.ownerBundleIdentifier,
                ownerPID: item.ownerPID,
                originalFrame: item.originalFrame,
                image: finalImage,
                isCollected: item.isCollected
            ))
        }

        let completedResult = backfillingTrustedGlyphAliases(
            in: result,
            trustedAliasKeys: uniqueAliasKeys
        )
        flushGlyphDictionariesIfNeeded()
        return completedResult
    }

    func activate(_ item: CapturedMenuBarItem) -> Bool {
        guard AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) else {
            return false
        }
        let currentFrame = currentFrame(for: item.id) ?? item.originalFrame
        let location = currentFrame.center
        let menuExtraOwnerPID = activationMenuExtraOwnerPID(for: item)

        // Prefer the accessibility action. This invokes the status item as a
        // button and never creates a mouse event, so the user's pointer stays put.
        var accessibilityOwnerPIDs: [pid_t] = []
        if let menuExtraOwnerPID {
            // A third-party status item can keep an AX frame from its former
            // right-side slot even after WindowServer places the real status
            // window to the left of the notch. Press the owning app's actual
            // kAXExtrasMenuBar child instead of relying on coordinate hit-test.
            if pressAccessibilityMenuExtra(
                item,
                ownerPID: menuExtraOwnerPID,
                currentFrame: currentFrame
            ) {
                return true
            }
            accessibilityOwnerPIDs.append(menuExtraOwnerPID)
        }
        if !accessibilityOwnerPIDs.contains(item.ownerPID) {
            accessibilityOwnerPIDs.append(item.ownerPID)
        }
        for ownerPID in accessibilityOwnerPIDs {
            if pressAccessibilityElement(at: location, ownerPID: ownerPID) {
                return true
            }
        }

        // Some legacy status items do not expose AXPress. Send their click only
        // to the hosting process/window instead of the global HID event stream;
        // targeted events also leave the real pointer untouched.
        guard let source = CGEventSource(stateID: .privateState) else { return false }

        guard
            let down = targetedEvent(
                type: .leftMouseDown,
                location: location,
                item: item,
                source: source,
                targetPID: menuExtraOwnerPID ?? item.ownerPID
            ),
            let up = targetedEvent(
                type: .leftMouseUp,
                location: location,
                item: item,
                source: source,
                targetPID: menuExtraOwnerPID ?? item.ownerPID
            )
        else {
            return false
        }

        let targetPID = menuExtraOwnerPID ?? item.ownerPID
        down.postToPid(targetPID)
        up.postToPid(targetPID)
        return true
    }

    private func activationMenuExtraOwnerPID(
        for item: CapturedMenuBarItem
    ) -> pid_t? {
        let candidateBundleIdentifier: String?
        candidateBundleIdentifier = applicationBundleIdentifier(
            from: item.stableIdentity
        ) ?? preDividerMenuExtraCandidates[item.id]?.candidate.bundleIdentifier

        guard
            let candidateBundleIdentifier,
            !candidateBundleIdentifier.isEmpty
        else {
            return menuExtraAXOwnerPIDs[item.id]
        }

        // The enclosing application owns the product identity, but its bare
        // helper process owns the actual AX menu extra. Route activation to
        // that live helper instead of the regular foreground application.
        if let candidate = preDividerMenuExtraCandidates[item.id]?.candidate,
           candidate.usesEnclosingApplicationIdentity,
           candidate.bundleIdentifier == candidateBundleIdentifier,
           let helper = NSRunningApplication(
               processIdentifier: candidate.processIdentifier
           ),
           !helper.isTerminated {
            return candidate.processIdentifier
        }
        let applications = NSRunningApplication.runningApplications(
            withBundleIdentifier: candidateBundleIdentifier
        ).filter { !$0.isTerminated }
        if applications.count == 1, let application = applications.first {
            return application.processIdentifier
        }

        // Retain the ephemeral mapping only when its live application still
        // has the same bundle identity. A recycled slot must not route a click
        // to the previous owner.
        if let cachedPID = menuExtraAXOwnerPIDs[item.id],
           NSRunningApplication(processIdentifier: cachedPID)?
            .bundleIdentifier == candidateBundleIdentifier {
            return cachedPID
        }
        return nil
    }

    private func applicationBundleIdentifier(
        from stableIdentity: String
    ) -> String? {
        let encodedMarker = "|app-b64="
        if let markerRange = stableIdentity.range(of: encodedMarker) {
            let encoded = stableIdentity[markerRange.upperBound...]
                .split(separator: "|", maxSplits: 1)
                .first
                .map(String.init)
            if let encoded,
               let data = Data(base64Encoded: encoded),
               let decoded = String(data: data, encoding: .utf8),
               !decoded.isEmpty {
                return decoded
            }
        }

        let bundleMarker = "|ax=bundle:"
        guard let markerRange = stableIdentity.range(of: bundleMarker) else {
            return nil
        }
        return stableIdentity[markerRange.upperBound...]
            .split(separator: "|", maxSplits: 1)
            .first
            .map(String.init)
    }

    private func pressAccessibilityMenuExtra(
        _ item: CapturedMenuBarItem,
        ownerPID: pid_t,
        currentFrame: CGRect
    ) -> Bool {
        let application = AXUIElementCreateApplication(ownerPID)
        AXUIElementSetMessagingTimeout(application, 0.08)

        var rawMenuBar: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                application,
                kAXExtrasMenuBarAttribute as CFString,
                &rawMenuBar
            ) == .success,
            let rawMenuBar,
            CFGetTypeID(rawMenuBar) == AXUIElementGetTypeID()
        else { return false }

        let menuBar = unsafeDowncast(rawMenuBar, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(menuBar, 0.08)
        var rawChildren: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                menuBar,
                kAXChildrenAttribute as CFString,
                &rawChildren
            ) == .success,
            let children = rawChildren as? NSArray
        else { return false }

        let elements: [AXUIElement] = children.compactMap { value in
            let object = value as AnyObject
            guard CFGetTypeID(object) == AXUIElementGetTypeID() else {
                return nil
            }
            let element = unsafeDowncast(object, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(element, 0.08)
            return element
        }
        guard !elements.isEmpty else { return false }

        // An identity learned while the item was in a safe visible slot is
        // stronger than geometry: AX can keep reporting that old geometry
        // after the genuine WindowServer window moves across the notch.
        var selectedElement: AXUIElement?
        if let expectedIdentity = preDividerMenuExtraCandidates[item.id]?
            .candidate.accessibilityIdentity {
            let identityMatches = elements.filter {
                Self.accessibilityIdentity(of: $0) == expectedIdentity
            }
            if identityMatches.count == 1 {
                selectedElement = identityMatches[0]
            }
        }

        if selectedElement == nil {
            let frameMatches = elements.filter { element in
                guard let frame = Self.accessibilityFrame(of: element) else {
                    return false
                }
                return abs(frame.midX - currentFrame.midX) <= 4 &&
                    abs(frame.midY - currentFrame.midY) <= 3 &&
                    abs(frame.width - currentFrame.width) <= 4
            }
            if frameMatches.count == 1 {
                selectedElement = frameMatches[0]
            }
        }

        // Most third-party helpers own exactly one status item. This remains
        // unambiguous even when that child's AX geometry is stale.
        if selectedElement == nil, elements.count == 1 {
            selectedElement = elements[0]
        }
        guard let selectedElement else { return false }

        let result = AXUIElementPerformAction(
            selectedElement,
            kAXPressAction as CFString
        )
        // Menu tracking can outlive the short AX messaging timeout. In that
        // case AppKit reports cannotComplete even though the menu is already
        // open. Treat it as consumed so a fallback click does not toggle the
        // newly opened menu closed again.
        return result == .success || result == .cannotComplete
    }

    func activateUsingAccessibility(_ item: CapturedMenuBarItem) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let currentFrame = currentFrame(for: item.id) ?? item.originalFrame
        return pressAccessibilityElement(at: currentFrame.center, ownerPID: item.ownerPID)
    }

    private func pressAccessibilityElement(at location: CGPoint, ownerPID: pid_t) -> Bool {
        let application = AXUIElementCreateApplication(ownerPID)
        var hitElement: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            application,
            Float(location.x),
            Float(location.y),
            &hitElement
        ) == .success, let hitElement else {
            return false
        }

        var candidate = hitElement
        for _ in 0..<5 {
            if AXUIElementPerformAction(candidate, kAXPressAction as CFString) == .success {
                return true
            }

            var parentValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                candidate,
                kAXParentAttribute as CFString,
                &parentValue
            ) == .success,
            let parentValue,
            CFGetTypeID(parentValue) == AXUIElementGetTypeID()
            else {
                break
            }
            candidate = unsafeDowncast(parentValue, to: AXUIElement.self)
        }
        return false
    }

    func moveMenuBarItem(
        _ item: CapturedMenuBarItem,
        destination: CGPoint,
        exactOrder: Bool = false,
        moveDestination: MenuBarMoveDestination
    ) async -> Bool {
        guard AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) else {
            return false
        }
        guard var frame = currentFrame(for: item.id) else { return false }
        let useExactInsertionEdge = exactOrder
        var effectiveDestination = destination
        var commandDragDestination: CGPoint?
        switch moveDestination {
        case .resident:
            if let controlFrame = windowFrame(named: "PABar.Control") {
                // AX position setters expect an item origin/center, but a
                // Command-drag must cross the control's inclusive insertion
                // edge.
                commandDragDestination = CGPoint(
                    x: controlFrame.minX,
                    y: controlFrame.midY
                )
                if !exactOrder {
                    // A hosted item such as PAPower can change width while its
                    // displayed value updates. Recompute the append center for
                    // the AX fallback so the right edge stays before Control.
                    effectiveDestination = CGPoint(
                        x: controlFrame.minX - frame.width / 2,
                        y: controlFrame.midY
                    )
                }
            }
        case .collected:
            if let dividerFrame = windowFrame(named: "PABar.HiddenDivider") {
                // The permanent and ordinary dividers are adjacent when both
                // are revealed. Dropping at an item's visual center leaves it
                // on the permanent-hidden side; crossing the ordinary
                // divider's insertion edge is what creates a native slot
                // between the two anchors.
                commandDragDestination = CGPoint(
                    x: dividerFrame.minX,
                    y: dividerFrame.midY
                )
            }
        case .hidden:
            if let dividerFrame = windowFrame(named: "PABar.AlwaysHiddenDivider") {
                commandDragDestination = CGPoint(
                    x: dividerFrame.minX,
                    y: dividerFrame.midY
                )
            }
        }

        // Ask the real menu-extra owner to reposition its AX child before
        // synthesizing any mouse input. Some status items (Notion is a common
        // example) open their popover on mouse-down even when Command is held,
        // so a targeted down/up pair is not a harmless first move attempt.
        // WindowServer hosts many third-party status windows inside
        // ControlCenter, so item.ownerPID is not necessarily the AX process
        // that owns the movable child.
        var axOwnerPIDs: [pid_t] = []
        if let menuExtraOwnerPID = menuExtraAXOwnerPIDs[item.id] {
            axOwnerPIDs.append(menuExtraOwnerPID)
        }
        if !axOwnerPIDs.contains(item.ownerPID) {
            axOwnerPIDs.append(item.ownerPID)
        }
        for axOwnerPID in axOwnerPIDs {
            let repositioned = repositionAccessibilityElement(
                sourceFrame: frame,
                ownerPID: axOwnerPID,
                targetOrigin: CGPoint(
                    x: effectiveDestination.x - frame.width / 2,
                    y: frame.minY
                )
            )
            guard repositioned else { continue }

            try? await Task.sleep(for: exactOrder ? .milliseconds(60) : .milliseconds(35))
            let verified: Bool
            switch moveDestination {
            case .resident:
                verified = isAtResidentAppendPosition(item)
            case .collected:
                verified = isAtCollectedPosition(item)
            case .hidden:
                verified = isAtHiddenPosition(item)
            }
            if verified {
                return true
            }
            if let refreshedFrame = currentFrame(for: item.id) {
                frame = refreshedFrame
            }
        }

        // Hosted menu extras can sit behind the notch, where the global HID
        // drag starts in another application's left menu. Keep the targeted
        // session as a compatibility fallback. It emits a real dragged event
        // (rather than a click-like down/up pair), so immediate-action status
        // items do not interpret an ordering move as activation.
        let canUsePureSystemDrag = isFrameOnScreen(frame) &&
            isFrameInAuxiliaryTopRightArea(frame)
        if !canUsePureSystemDrag,
           item.ownerBundleIdentifier == "com.apple.controlcenter" ||
            menuExtraAXOwnerPIDs[item.id] != nil,
           await targetedCommandSessionMove(
               item,
               commandDragDestination: commandDragDestination ?? effectiveDestination,
               moveDestination: moveDestination,
               startFrame: frame
           ) {
            return true
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }

        source.localEventsSuppressionInterval = 0
        let start = frame.center
        let originalMouseLocation = CGEvent(source: nil)?.location ?? start
        let displayID = CGMainDisplayID()
        var commandIsDown = false
        CGDisplayHideCursor(displayID)
        defer {
            if commandIsDown,
               let commandUp = CGEvent(
                   keyboardEventSource: source,
                   virtualKey: 55,
                   keyDown: false
               ) {
                commandUp.flags = []
                commandUp.post(tap: .cghidEventTap)
            }
            CGWarpMouseCursorPosition(originalMouseLocation)
            CGDisplayShowCursor(displayID)
        }

        func post(_ type: CGEventType, at location: CGPoint) -> Bool {
            guard let event = CGEvent(
                mouseEventSource: source,
                mouseType: type,
                mouseCursorPosition: location,
                mouseButton: .left
            ) else { return false }
            event.flags = .maskCommand
            event.post(tap: .cghidEventTap)
            return true
        }

        // WindowServer needs a real hover/update at the source before the
        // Command-drag starts. Beginning with mouseDown at a remote coordinate
        // is ignored by several status items on macOS 26.
        CGWarpMouseCursorPosition(start)
        try? await Task.sleep(for: .milliseconds(80))
        guard post(.mouseMoved, at: start) else { return false }
        try? await Task.sleep(for: .milliseconds(55))

        guard let commandDown = CGEvent(
            keyboardEventSource: source,
            virtualKey: 55,
            keyDown: true
        ) else { return false }
        commandDown.flags = .maskCommand
        commandDown.post(tap: .cghidEventTap)
        commandIsDown = true
        try? await Task.sleep(for: .milliseconds(60))

        guard post(.leftMouseDown, at: start) else { return false }
        try? await Task.sleep(for: .milliseconds(8))

        let dragDestination: CGPoint
        if let commandDragDestination {
            // Every PABar zone is separated by an inclusive native insertion
            // edge. Do not substitute the AX center point for a Command-drag.
            dragDestination = commandDragDestination
        } else if useExactInsertionEdge {
            guard let controlFrame = windowFrame(named: "PABar.Control") else { return false }
            // The control's left edge is inclusive for the native status-item
            // drag hit test. One point before it leaves the item flush against
            // the revealed divider without rewriting AppKit's preferred slot.
            dragDestination = CGPoint(x: controlFrame.minX, y: controlFrame.midY)
        } else {
            dragDestination = effectiveDestination
        }

        for step in 1...12 {
            let progress = CGFloat(step) / 12
            let point = CGPoint(
                x: start.x + (dragDestination.x - start.x) * progress,
                y: start.y + (dragDestination.y - start.y) * progress
            )
            guard post(.leftMouseDragged, at: point) else { return false }
            try? await Task.sleep(for: .milliseconds(24))
        }

        guard post(.leftMouseUp, at: dragDestination) else { return false }
        try? await Task.sleep(for: .milliseconds(80))
        if let commandUp = CGEvent(
            keyboardEventSource: source,
            virtualKey: 55,
            keyDown: false
        ) {
            commandUp.flags = []
            commandUp.post(tap: .cghidEventTap)
            commandIsDown = false
        }
        return await waitForMoveVerification(
            of: item,
            destination: moveDestination
        )
    }

    private func targetedCommandSessionMove(
        _ item: CapturedMenuBarItem,
        commandDragDestination: CGPoint,
        moveDestination: MenuBarMoveDestination,
        startFrame: CGRect
    ) async -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }

        // Deliver ordering events to the process that owns the native status
        // window (normally Control Center), not to the third-party app behind
        // its AX child. Sending mouse-down directly to Notion-like apps can
        // invoke their action before WindowServer recognizes the drag.
        let targetPID = item.ownerPID
        let start = startFrame.center
        let originalMouseLocation = CGEvent(source: nil)?.location ?? start
        let displayID = CGMainDisplayID()
        CGDisplayHideCursor(displayID)
        defer {
            CGWarpMouseCursorPosition(originalMouseLocation)
            CGDisplayShowCursor(displayID)
        }

        source.localEventsSuppressionInterval = 0.02
        source.setLocalEventsFilterDuringSuppressionState(
            CGEventFilterMask(rawValue: 6),
            state: .eventSuppressionStateSuppressionInterval
        )
        CGWarpMouseCursorPosition(start)
        try? await Task.sleep(for: .milliseconds(80))

        guard let down = targetedEvent(
            type: .leftMouseDown,
            location: start,
            item: item,
            source: source,
            targetPID: targetPID,
            command: true,
            sourceUserData: 0x539
        ) else { return false }
        down.postToPid(targetPID)
        try? await Task.sleep(for: .milliseconds(2))

        // Cross the drag threshold immediately. The prior down/pause/up shape
        // was indistinguishable from a click to immediate-action status items.
        let deltaX = commandDragDestination.x - start.x
        let deltaY = commandDragDestination.y - start.y
        let distance = max(hypot(deltaX, deltaY), 1)
        let primingScale = min(1, 10 / distance)
        let primingLocation = CGPoint(
            x: start.x + deltaX * primingScale,
            y: start.y + deltaY * primingScale
        )
        CGWarpMouseCursorPosition(primingLocation)
        guard let primingDrag = targetedEvent(
            type: .leftMouseDragged,
            location: primingLocation,
            item: item,
            source: source,
            targetPID: targetPID,
            command: true,
            sourceUserData: 0x53b
        ) else { return false }
        primingDrag.postToPid(targetPID)
        try? await Task.sleep(for: .milliseconds(10))

        let dragLocation = CGPoint(
            x: start.x + (commandDragDestination.x - start.x) * 0.55,
            y: start.y + (commandDragDestination.y - start.y) * 0.55
        )
        CGWarpMouseCursorPosition(dragLocation)
        guard let dragged = targetedEvent(
            type: .leftMouseDragged,
            location: dragLocation,
            item: item,
            source: source,
            targetPID: targetPID,
            command: true,
            sourceUserData: 0x53b
        ) else { return false }
        dragged.postToPid(targetPID)
        try? await Task.sleep(for: .milliseconds(36))

        CGWarpMouseCursorPosition(commandDragDestination)
        if let finalDragged = targetedEvent(
            type: .leftMouseDragged,
            location: commandDragDestination,
            item: item,
            source: source,
            targetPID: targetPID,
            command: true,
            sourceUserData: 0x53b
        ) {
            finalDragged.postToPid(targetPID)
        }
        try? await Task.sleep(for: .milliseconds(36))
        guard let up = targetedEvent(
            type: .leftMouseUp,
            location: commandDragDestination,
            item: item,
            source: source,
            targetPID: targetPID,
            command: true,
            sourceUserData: 0x53c
        ) else { return false }
        up.postToPid(targetPID)
        try? await Task.sleep(for: .milliseconds(100))

        return await waitForMoveVerification(
            of: item,
            destination: moveDestination
        )
    }

    /// Resolves a hosted generic status window after it has been placed in a
    /// safe, visible slot. The system-wide hit is reliable there because it
    /// is no longer under the notch or the frontmost app's left menu.
    @discardableResult
    func indexMenuExtraFromSafeSlot(
        for windowID: CGWindowID,
        persist: Bool = true
    ) -> Bool {
        let allMetadata = menuBarWindowMetadata()
        guard let metadata = allMetadata.first(where: {
            $0.windowID == windowID
        }) else {
            return false
        }

        let enclosingApplicationCandidate = verifiedEnclosingApplicationGlyphPairs(
            for: allMetadata
        )[windowID]
        let hitCandidate: MenuExtraDisplayCandidate? = {
            guard let element = systemWideElement(at: metadata.frame.center) else {
                return nil
            }
            var hitPID: pid_t = 0
            guard AXUIElementGetPid(element, &hitPID) == .success else {
                return nil
            }
            return safeSlotMenuExtraCandidate(
                for: metadata,
                hitElement: element,
                hitPID: hitPID
            )
        }()

        guard let candidate = hitCandidate ?? enclosingApplicationCandidate else {
            return false
        }

        guard
            let accessibilityIdentity = durableCandidateAccessibilityIdentity(candidate),
            let displayName = friendlyDisplayName(for: candidate)
        else {
            return false
        }
        let stableIdentity = "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)|ax=\(accessibilityIdentity)"
        sessionIdentityCache[windowID] = StableIdentityCacheEntry(
            identity: stableIdentity,
            windowName: metadata.windowName,
            ownerBundleIdentifier: metadata.ownerBundleIdentifier,
            ownerPID: metadata.ownerPID,
            width: metadata.frame.width,
            height: metadata.frame.height
        )
        rememberConfirmedDisplayName(
            displayName,
            for: stableIdentity,
            metadata: metadata,
            candidate: candidate
        )

        preDividerMenuExtraCandidates[windowID] = PreDividerMenuExtraObservation(
            candidate: candidate,
            windowName: metadata.windowName,
            ownerBundleIdentifier: metadata.ownerBundleIdentifier,
            ownerPID: metadata.ownerPID,
            width: metadata.frame.width,
            height: metadata.frame.height
        )
        menuExtraAXOwnerPIDs[windowID] = candidate.processIdentifier
        if persist {
            persistMenuExtraAlias(
                candidate,
                metadata: metadata
            )
        }
        indexSafeSlotGlyph(
            metadata: metadata,
            stableIdentity: stableIdentity,
            displayName: displayName,
            persist: persist
        )
        return true
    }

    /// Re-scan the application after the item reaches the safe slot. The
    /// earlier full-bar scan can still contain the item's old hidden frame;
    /// using the live frame and hit element here also lets an application with
    /// multiple menu extras identify the exact child instead of failing the
    /// previous one-candidate-per-PID requirement.
    private func safeSlotMenuExtraCandidate(
        for metadata: WindowMetadata,
        hitElement: AXUIElement,
        hitPID: pid_t
    ) -> MenuExtraDisplayCandidate? {
        var candidates = menuExtraDisplayCandidates.filter {
            $0.processIdentifier == hitPID
        }

        if let application = NSRunningApplication(processIdentifier: hitPID),
           let applicationName = application.localizedName?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !applicationName.isEmpty,
           let bundleIdentifier = application.bundleIdentifier?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleIdentifier.isEmpty {
            let rescanned = Self.scanMenuExtraDisplayCandidates([
                MenuExtraApplicationSnapshot(
                    processIdentifier: hitPID,
                    localizedName: applicationName,
                    bundleIdentifier: bundleIdentifier,
                    bundleURL: application.bundleURL,
                    usesEnclosingApplicationIdentity: false
                )
            ])
            if !rescanned.isEmpty {
                menuExtraDisplayCandidates.removeAll {
                    $0.processIdentifier == hitPID
                }
                menuExtraDisplayCandidates.append(contentsOf: rescanned)
                candidates = rescanned
            }
        }

        guard !candidates.isEmpty else { return nil }
        let hitIdentities = accessibilityIdentityChain(from: hitElement)
        let frameMatches = candidates.filter {
            frameMatchesMenuExtraCandidate($0, metadata: metadata)
        }
        if !hitIdentities.isEmpty {
            let exactMatches = frameMatches.filter {
                $0.accessibilityIdentity.map(hitIdentities.contains) == true
            }
            if exactMatches.count == 1 {
                return exactMatches[0]
            }
        }
        if frameMatches.count == 1 {
            return frameMatches[0]
        }

        if !hitIdentities.isEmpty {
            let identityMatches = candidates.filter {
                $0.accessibilityIdentity.map(hitIdentities.contains) == true
            }
            if identityMatches.count == 1 {
                return identityMatches[0]
            }
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private func accessibilityIdentityChain(
        from element: AXUIElement
    ) -> Set<String> {
        var identities: Set<String> = []
        var candidate = element
        for _ in 0..<5 {
            if let identity = Self.accessibilityIdentity(of: candidate) {
                identities.insert(identity)
            }

            var parentValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                candidate,
                kAXParentAttribute as CFString,
                &parentValue
            ) == .success,
            let parentValue,
            CFGetTypeID(parentValue) == AXUIElementGetTypeID()
            else {
                break
            }
            candidate = unsafeDowncast(parentValue, to: AXUIElement.self)
        }
        return identities
    }

    /// Save the safe-slot capture under the resolved name as well as the
    /// durable identity. On a later launch, the same trusted glyph can restore
    /// both fields; a placeholder discovery can no longer recover the icon
    /// while leaving its label as “系统项目”.
    private func indexSafeSlotGlyph(
        metadata: WindowMetadata,
        stableIdentity: String,
        displayName: String,
        persist: Bool
    ) {
        guard
            metadata.windowName != "Clock",
            let image = privateCapture(
                windowID: metadata.windowID,
                size: metadata.frame.size
            ),
            hasVisibleContent(image)
        else { return }

        let indexedItem = CapturedMenuBarItem(
            id: metadata.windowID,
            stableIdentity: stableIdentity,
            name: displayName,
            windowName: metadata.windowName,
            ownerName: metadata.ownerName,
            ownerBundleIdentifier: metadata.ownerBundleIdentifier,
            ownerPID: metadata.ownerPID,
            originalFrame: metadata.frame,
            image: image,
            isCollected: false
        )
        rememberSessionGlyph(image, for: indexedItem)
        guard persist else { return }
        persistNativeGlyph(
            image,
            for: indexedItem,
            aliasKey: glyphAliasKey(for: indexedItem)
        )
        flushGlyphDictionariesIfNeeded()
    }

    /// Replaces a legacy 1× glyph only while the genuine status window is
    /// visibly composited in the right safe area. Capturing there yields real
    /// Retina pixels; enlarging an off-screen cache cannot recreate them.
    @discardableResult
    func recaptureRetinaGlyphFromSafeSlot(
        for item: CapturedMenuBarItem
    ) -> NSImage? {
        guard
            item.windowName != "Clock",
            let metadata = menuBarWindowMetadata().first(where: {
                $0.windowID == item.id
            }),
            metadata.ownerBundleIdentifier == item.ownerBundleIdentifier,
            metadata.ownerPID == item.ownerPID,
            isFrameOnScreen(metadata.frame),
            isFrameInAuxiliaryTopRightArea(metadata.frame),
            let image = privateCapture(
                windowID: metadata.windowID,
                size: metadata.frame.size
            ),
            hasRetinaBacking(image, for: metadata.frame.size)
        else { return nil }

        let refreshed = CapturedMenuBarItem(
            id: metadata.windowID,
            stableIdentity: item.stableIdentity,
            name: item.name,
            windowName: metadata.windowName,
            ownerName: metadata.ownerName,
            ownerBundleIdentifier: metadata.ownerBundleIdentifier,
            ownerPID: metadata.ownerPID,
            originalFrame: metadata.frame,
            image: image,
            isCollected: false
        )
        rememberSessionGlyph(image, for: refreshed)
        persistNativeGlyph(
            image,
            for: refreshed,
            aliasKey: Self.isMeaningfulDisplayName(refreshed.name)
                ? glyphAliasKey(for: refreshed)
                : nil
        )
        flushGlyphDictionariesIfNeeded()
        return image
    }

    private func systemWideElement(at point: CGPoint) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            system,
            Float(point.x),
            Float(point.y),
            &element
        ) == .success else {
            return nil
        }
        return element
    }

    private func isAtResidentAppendPosition(_ item: CapturedMenuBarItem) -> Bool {
        guard let frame = currentFrame(for: item.id) else { return false }
        guard
            isFrameOnScreen(frame),
            isFrameInAuxiliaryTopRightArea(frame)
        else { return false }
        let tolerance: CGFloat = 2.5
        guard let dividerFrame = windowFrame(named: "PABar.HiddenDivider"),
              let controlFrame = windowFrame(named: "PABar.Control")
        else { return false }
        return frame.minX >= dividerFrame.maxX - tolerance &&
            frame.maxX <= controlFrame.minX + tolerance
    }

    private func isAtCollectedPosition(_ item: CapturedMenuBarItem) -> Bool {
        guard
            let frame = currentFrame(for: item.id),
            let dividerFrame = windowFrame(named: "PABar.HiddenDivider")
        else { return false }

        let tolerance: CGFloat = 2.5
        if let alwaysHiddenDividerFrame = windowFrame(
            named: "PABar.AlwaysHiddenDivider"
        ) {
            return frame.minX >= alwaysHiddenDividerFrame.maxX - tolerance &&
                frame.maxX <= dividerFrame.minX + tolerance
        }
        return frame.maxX <= dividerFrame.minX + tolerance
    }

    private func isAtHiddenPosition(_ item: CapturedMenuBarItem) -> Bool {
        guard
            let frame = currentFrame(for: item.id),
            let dividerFrame = windowFrame(named: "PABar.AlwaysHiddenDivider")
        else { return false }

        let tolerance: CGFloat = 2.5
        return frame.maxX <= dividerFrame.minX + tolerance
    }

    private func waitForMoveVerification(
        of item: CapturedMenuBarItem,
        destination: MenuBarMoveDestination
    ) async -> Bool {
        for _ in 0..<12 {
            guard !Task.isCancelled else { return false }

            let verified: Bool
            switch destination {
            case .resident:
                verified = isAtResidentAppendPosition(item)
            case .collected:
                verified = isAtCollectedPosition(item)
            case .hidden:
                verified = isAtHiddenPosition(item)
            }
            if verified { return true }

            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    private func windowFrame(named windowName: String) -> CGRect? {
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

    private func repositionAccessibilityElement(
        sourceFrame: CGRect,
        ownerPID: pid_t,
        targetOrigin: CGPoint
    ) -> Bool {
        let application = AXUIElementCreateApplication(ownerPID)
        func setPosition(on candidate: AXUIElement) -> Bool {
            var isSettable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(
                candidate,
                kAXPositionAttribute as CFString,
                &isSettable
            ) == .success, isSettable.boolValue {
                var point = targetOrigin
                if let value = AXValueCreate(.cgPoint, &point),
                   AXUIElementSetAttributeValue(
                       candidate,
                       kAXPositionAttribute as CFString,
                       value
                   ) == .success {
                    return true
                }
            }
            return false
        }

        func setPositionOnHierarchy(from element: AXUIElement) -> Bool {
            var candidate = element
            for _ in 0..<5 {
                if setPosition(on: candidate) {
                    return true
                }

                var parentValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(
                    candidate,
                    kAXParentAttribute as CFString,
                    &parentValue
                ) == .success,
                let parentValue,
                CFGetTypeID(parentValue) == AXUIElementGetTypeID()
                else {
                    return false
                }
                candidate = unsafeDowncast(parentValue, to: AXUIElement.self)
            }
            return false
        }

        // The owner application's extras menu bar remains addressable even
        // when WindowServer places the hosted status window under the notch.
        // Match its real child by geometry instead of relying on a physical
        // hit-test at the obscured source point.
        var bestChild: AXUIElement?
        var bestScore = CGFloat.greatestFiniteMagnitude

        var rawMenuBar: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            application,
            kAXExtrasMenuBarAttribute as CFString,
            &rawMenuBar
        ) == .success,
           let rawMenuBar,
           CFGetTypeID(rawMenuBar) == AXUIElementGetTypeID() {
            let menuBar = unsafeDowncast(rawMenuBar, to: AXUIElement.self)
            var rawChildren: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                menuBar,
                kAXChildrenAttribute as CFString,
                &rawChildren
            ) == .success,
               let children = rawChildren as? NSArray {
                for value in children {
                    let object = value as AnyObject
                    guard CFGetTypeID(object) == AXUIElementGetTypeID() else { continue }
                    let child = unsafeDowncast(object, to: AXUIElement.self)
                    guard let childFrame = Self.accessibilityFrame(of: child),
                          childFrame.width > 0,
                          childFrame.height > 0
                    else { continue }

                    let centerDistance = hypot(
                        childFrame.midX - sourceFrame.midX,
                        childFrame.midY - sourceFrame.midY
                    )
                    let overlaps = childFrame.intersects(sourceFrame) ||
                        childFrame.contains(sourceFrame.center) ||
                        sourceFrame.contains(childFrame.center)
                    guard overlaps else { continue }

                    let widthDifference = abs(childFrame.width - sourceFrame.width) * 0.5
                    let heightDifference = abs(childFrame.height - sourceFrame.height) * 0.5
                    let score = centerDistance + widthDifference + heightDifference
                    if score < bestScore {
                        bestScore = score
                        bestChild = child
                    }
                }
            }
        }

        if let bestChild {
            if setPositionOnHierarchy(from: bestChild) {
                return true
            }
        }

        // Preserve the fast path for an on-screen item. During a notch
        // reflow, however, CopyElementAtPosition can return only the menu-bar
        // root or a stale ancestor, so it is deliberately tried only after
        // the geometry-matched extras child.
        var hitElement: AXUIElement?
        if AXUIElementCopyElementAtPosition(
            application,
            Float(sourceFrame.midX),
            Float(sourceFrame.midY),
            &hitElement
        ) == .success,
           let hitElement,
           setPositionOnHierarchy(from: hitElement) {
            return true
        }
        return false
    }

    func frame(for windowID: CGWindowID) -> CGRect? {
        currentFrame(for: windowID)
    }

    func isFrameOnScreen(_ frame: CGRect) -> Bool {
        NSScreen.screens.contains { screen in
            frame.maxX > screen.frame.minX &&
                frame.minX < screen.frame.maxX &&
                frame.maxY > screen.frame.minY &&
                frame.minY < screen.frame.maxY
        }
    }

    private func currentFrame(for windowID: CGWindowID) -> CGRect? {
        guard
            let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]],
            let info = list.first(where: {
                ($0[kCGWindowNumber as String] as? CGWindowID) == windowID
            }),
            let bounds = info[kCGWindowBounds as String] as? NSDictionary,
            let frame = CGRect(dictionaryRepresentation: bounds),
            frame.width > 0,
            frame.height > 0,
            frame.minX.isFinite,
            frame.maxX.isFinite,
            frame.minY.isFinite,
            frame.maxY.isFinite
        else { return nil }
        return frame
    }

    private func capture(window: SCWindow, size: CGSize) async throws -> NSImage {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.width = max(Int(size.width * 2), 2)
        configuration.height = max(Int(size.height * 2), 2)
        configuration.scalesToFit = true
        configuration.showsCursor = false
        configuration.captureResolution = .best

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
        return NSImage(cgImage: cgImage, size: size)
    }

    private func privateCapture(windowID: CGWindowID, size: CGSize) -> NSImage? {
        var lowerResolutionFallback: NSImage?
        if let cgImage = WindowServerCaptureBridge.shared.capture(windowID: windowID) {
            let image = NSImage(cgImage: cgImage, size: size)
            if hasVisibleContent(image) {
                if hasRetinaBacking(image, for: size) {
                    return image
                }
                lowerResolutionFallback = image
            }
        }

        guard let cgImage = PrivateCGWindowListCreateImage(
            .null,
            .optionIncludingWindow,
            windowID,
            [.boundsIgnoreFraming, .bestResolution]
        ) else { return lowerResolutionFallback }
        let image = NSImage(cgImage: cgImage, size: size)
        return hasVisibleContent(image) ? image : lowerResolutionFallback
    }

    private func hasRetinaBacking(_ image: NSImage, for size: CGSize) -> Bool {
        let minimumWidth = Int(ceil(size.width * 1.75))
        let minimumHeight = Int(ceil(size.height * 1.75))
        return image.representations.contains {
            $0.pixelsWide >= minimumWidth && $0.pixelsHigh >= minimumHeight
        }
    }

    private func persistNativeGlyph(
        _ image: NSImage,
        for item: CapturedMenuBarItem,
        aliasKey: String?
    ) {
        guard
            let data = image.tiffRepresentation,
            !data.isEmpty,
            data.count <= 256 * 1024
        else { return }

        if MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity),
           persistedNativeGlyphs[item.stableIdentity]?.tiffRepresentation != data,
           persistedNativeGlyphs[item.stableIdentity].map({
               !shouldKeepHigherResolution($0, over: image, for: item)
           }) ?? true {
            persistedNativeGlyphs[item.stableIdentity] = image
            glyphCacheNeedsFlush = true
        }
        if let aliasKey,
           persistedNativeGlyphAliases[aliasKey]?.tiffRepresentation != data,
           persistedNativeGlyphAliases[aliasKey].map({
               !shouldKeepHigherResolution($0, over: image, for: item)
           }) ?? true {
            persistedNativeGlyphAliases[aliasKey] = image
            glyphCacheNeedsFlush = true
        }
    }

    private func shouldKeepHigherResolution(
        _ existing: NSImage,
        over replacement: NSImage,
        for item: CapturedMenuBarItem
    ) -> Bool {
        // Wide status items often display changing text (weather, power, and
        // similar values), where freshness is more important than resolution.
        // Small glyph-only items are safe to protect from an off-screen 1×
        // sample overwriting a genuine Retina capture.
        item.originalFrame.width <= 48 &&
            hasRetinaBacking(existing, for: item.originalFrame.size) &&
            !hasRetinaBacking(replacement, for: item.originalFrame.size)
    }

    private func preferredGlyphImage(
        fresh: NSImage?,
        fallbacks: [NSImage?],
        for item: CapturedMenuBarItem
    ) -> NSImage? {
        if let fresh,
           hasRetinaBacking(fresh, for: item.originalFrame.size) {
            return fresh
        }
        if item.originalFrame.width <= 48,
           let retinaFallback = fallbacks.compactMap({ $0 }).first(where: {
               hasRetinaBacking($0, for: item.originalFrame.size)
           }) {
            return retinaFallback
        }
        return fresh ?? fallbacks.compactMap({ $0 }).first
    }

    private func persistedNativeGlyph(
        for item: CapturedMenuBarItem,
        uniqueAliasKeys: Set<String>
    ) -> NSImage? {
        if MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) {
            if let exact = persistedNativeGlyphs[item.stableIdentity] {
                return exact
            }

            let base = durableIdentityBase(item.stableIdentity)
            let matches = persistedNativeGlyphs.filter {
                durableIdentityBase($0.key) == base
            }
            if matches.count == 1 {
                return matches.first?.value
            }

            // A collected window may lose its AX title while it is off-screen.
            // When the display name is itself the unique persisted AX title,
            // bridge that transient identity gap without guessing among
            // same-shaped Item-0 windows.
            let titlePrefix = "\(item.ownerBundleIdentifier)|window=\(item.windowName)|ax=title:\(item.name)"
            let titleMatches = persistedNativeGlyphs.filter {
                $0.key.hasPrefix(titlePrefix)
            }
            if titleMatches.count == 1, let image = titleMatches.first?.value {
                return image
            }
        }

        let aliasKey = glyphAliasKey(for: item)
        guard Self.isMeaningfulDisplayName(item.name),
              uniqueAliasKeys.contains(aliasKey)
        else { return nil }
        return persistedNativeGlyphAliases[aliasKey]
    }

    private func glyphAliasKey(for item: CapturedMenuBarItem) -> String {
        "\(item.ownerBundleIdentifier)|window=\(item.windowName)|name=\(item.name)"
    }

    /// A placeholder can survive discovery even when an earlier capture saved
    /// the same native glyph under a real name. Backfill only when the current
    /// glyph bytes and owner/window context identify exactly one meaningful
    /// alias. This deliberately refuses same-glyph collisions (including
    /// hosted slots) and never uses an ordinal or CGWindowID as evidence.
    private func nativeGlyphBackfilledDisplayName(
        for item: CapturedMenuBarItem,
        image: NSImage?
    ) -> String? {
        guard
            !Self.isMeaningfulDisplayName(item.name),
            let image,
            let signature = nativeGlyphSignature(image)
        else { return nil }

        let prefix = "\(item.ownerBundleIdentifier)|window=\(item.windowName)|name="
        let names = Set(
            persistedNativeGlyphAliases.compactMap { key, aliasImage -> String? in
                guard
                    key.hasPrefix(prefix),
                    let aliasSignature = nativeGlyphSignature(aliasImage),
                    aliasSignature == signature
                else { return nil }
                let name = String(key.dropFirst(prefix.count))
                return Self.isMeaningfulDisplayName(name) ? name : nil
            }
        )
        guard names.count == 1 else { return nil }
        return names.first
    }

    private func nativeGlyphSignature(_ image: NSImage) -> Data? {
        let side = 64
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bitmapFormat: [],
            bytesPerRow: 0,
            bitsPerPixel: 0
        ),
        let context = NSGraphicsContext(bitmapImageRep: bitmap),
        let bitmapData = bitmap.bitmapData
        else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .none
        image.draw(
            in: NSRect(x: 0, y: 0, width: side, height: side),
            from: NSRect(origin: .zero, size: image.size),
            operation: .copy,
            fraction: 1
        )
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return Data(bytes: bitmapData, count: bitmap.bytesPerRow * side)
    }

    private func uniqueGlyphAliasKeys(
        for items: [CapturedMenuBarItem]
    ) -> Set<String> {
        let eligibleItems = items.filter {
            Self.isMeaningfulDisplayName($0.name)
        }
        let groups = Dictionary(
            grouping: eligibleItems,
            by: glyphAliasKey(for:)
        )
        return Set(groups.compactMap { key, group in
            if group.count == 1,
               let item = group.first,
               MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) ||
                !isPlaceholderWindowName(item.windowName) {
                return key
            }
            return isTrustedDuplicateApplicationGlyphGroup(group) ? key : nil
        })
    }

    /// A duplicate application launch may expose two status items with the
    /// same bundle, path, and friendly name but no per-item AX identifier.
    /// The earlier full reciprocal geometry pass proves which live PID owns
    /// each WindowServer slot. That proof is sufficient to share only the
    /// menu glyph; it still does not create a durable layout identity.
    private func isTrustedDuplicateApplicationGlyphGroup(
        _ items: [CapturedMenuBarItem]
    ) -> Bool {
        guard items.count >= 2 else { return false }
        let candidates = items.compactMap {
            currentDuplicateApplicationNamePairs[$0.id]
        }
        guard candidates.count == items.count,
              let firstCandidate = candidates.first,
              let firstPath = firstCandidate.bundleURL?
                .resolvingSymlinksInPath()
                .standardizedFileURL.path,
              let firstName = friendlyDisplayName(for: firstCandidate)
        else { return false }

        let mappedWindowIDs = Set(
            currentDuplicateApplicationNamePairs.compactMap { entry in
                entry.value.bundleIdentifier == firstCandidate.bundleIdentifier
                    ? entry.key
                    : nil
            }
        )
        guard mappedWindowIDs == Set(items.map(\.id)),
              Set(candidates.map(\.processIdentifier)).count == items.count
        else { return false }

        return candidates.allSatisfy { candidate in
            candidate.bundleIdentifier == firstCandidate.bundleIdentifier &&
                candidate.bundleURL?
                    .resolvingSymlinksInPath()
                    .standardizedFileURL.path == firstPath &&
                friendlyDisplayName(for: candidate) == firstName
        }
    }

    /// A successful capture from one verified duplicate can arrive after its
    /// sibling was processed. Perform one final pass so that result also
    /// fills earlier missing cards during the same refresh.
    private func backfillingTrustedGlyphAliases(
        in items: [CapturedMenuBarItem],
        trustedAliasKeys: Set<String>
    ) -> [CapturedMenuBarItem] {
        items.map { item in
            let aliasKey = glyphAliasKey(for: item)
            guard trustedAliasKeys.contains(aliasKey),
                  let aliasImage = persistedNativeGlyphAliases[aliasKey],
                  let resolvedImage = preferredGlyphImage(
                      fresh: item.image,
                      fallbacks: [aliasImage],
                      for: item
                  )
            else { return item }

            return CapturedMenuBarItem(
                id: item.id,
                stableIdentity: item.stableIdentity,
                name: item.name,
                windowName: item.windowName,
                ownerName: item.ownerName,
                ownerBundleIdentifier: item.ownerBundleIdentifier,
                ownerPID: item.ownerPID,
                originalFrame: item.originalFrame,
                image: resolvedImage,
                isCollected: item.isCollected
            )
        }
    }

    private func flushGlyphDictionariesIfNeeded() {
        guard glyphCacheNeedsFlush else { return }
        glyphCacheNeedsFlush = false

        var encodedGlyphs = persistedNativeGlyphs.compactMapValues(\.tiffRepresentation)
        if encodedGlyphs.count > Self.maximumPersistedNativeGlyphs {
            for key in encodedGlyphs.keys.sorted().prefix(encodedGlyphs.count - Self.maximumPersistedNativeGlyphs) {
                encodedGlyphs.removeValue(forKey: key)
                persistedNativeGlyphs.removeValue(forKey: key)
            }
        }

        var encodedAliases = persistedNativeGlyphAliases.compactMapValues(\.tiffRepresentation)
        if encodedAliases.count > Self.maximumPersistedNativeGlyphs {
            for key in encodedAliases.keys.sorted().prefix(encodedAliases.count - Self.maximumPersistedNativeGlyphs) {
                encodedAliases.removeValue(forKey: key)
                persistedNativeGlyphAliases.removeValue(forKey: key)
            }
        }

        UserDefaults.standard.set(encodedGlyphs, forKey: Self.persistedNativeGlyphsKey)
        UserDefaults.standard.set(encodedAliases, forKey: Self.persistedNativeGlyphAliasesKey)
    }

    private func durableIdentityBase(_ identity: String) -> String {
        let markers = ["|ax=", "|size="]
        guard let range = markers
            .compactMap({ identity.range(of: $0) })
            .min(by: { $0.lowerBound < $1.lowerBound })
        else { return identity }
        return String(identity[..<range.lowerBound])
    }

    private func targetedEvent(
        type: CGEventType,
        location: CGPoint,
        item: CapturedMenuBarItem,
        source: CGEventSource,
        targetPID: pid_t? = nil,
        command: Bool = false,
        sourceUserData: Int64? = nil
    ) -> CGEvent? {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: location,
            mouseButton: .left
        ) else { return nil }

        let windowID = Int64(item.id)
        event.flags = command ? .maskCommand : []
        event.setIntegerValueField(
            .eventTargetUnixProcessID,
            value: Int64(targetPID ?? item.ownerPID)
        )
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: windowID)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: windowID)
        if let privateWindowIDField = CGEventField(rawValue: 0x33) {
            event.setIntegerValueField(privateWindowIDField, value: windowID)
        }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        if let sourceUserData,
           let sourceUserDataField = CGEventField(rawValue: 42) {
            event.setIntegerValueField(sourceUserDataField, value: sourceUserData)
        }
        if (command || sourceUserData != nil),
           let sourceStateIDField = CGEventField(rawValue: 45) {
            event.setIntegerValueField(sourceStateIDField, value: 1)
        }
        return event
    }

    private struct WindowMetadata {
        let windowID: CGWindowID
        let windowName: String
        let ownerName: String
        let ownerBundleIdentifier: String
        let ownerPID: pid_t
        let frame: CGRect
        let accessibilityIdentity: String?
    }

    private struct MenuBarReplicaAnchor {
        let controlFrame: CGRect
        let dividerFrame: CGRect?
        let displayBounds: CGRect?
    }

    private struct MenuBarReplicaContext {
        let anchors: [MenuBarReplicaAnchor]
        let preferredIndex: Int
        let primaryDisplayBounds: CGRect
        let hasCompleteCoverage: Bool
    }

    private struct MenuBarMetadataSnapshot {
        let metadata: [WindowMetadata]
        let hasCompleteReplicaCoverage: Bool
    }

    private func menuBarWindowMetadata() -> [WindowMetadata] {
        menuBarMetadataSnapshot().metadata
    }

    private func menuBarMetadataSnapshot() -> MenuBarMetadataSnapshot {
        guard let rawList = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else {
            return MenuBarMetadataSnapshot(
                metadata: [],
                hasCompleteReplicaCoverage: false
            )
        }

        let replicaContext = menuBarReplicaContext(from: rawList)

        let metadata: [WindowMetadata] = rawList.compactMap { info in
            guard
                let layer = info[kCGWindowLayer as String] as? Int,
                layer == Int(CGWindowLevelForKey(.statusWindow)),
                let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds),
                frame.width > 0,
                frame.height > 0,
                frame.minX.isFinite,
                frame.maxX.isFinite,
                frame.minY.isFinite,
                frame.maxY.isFinite
            else { return nil }

            let windowName = info[kCGWindowName as String] as? String ?? ""
            let ownerName = info[kCGWindowOwnerName as String] as? String ?? "菜单栏项目"
            let ownerBundleIdentifier = NSRunningApplication(
                processIdentifier: ownerPID
            )?.bundleIdentifier ?? "owner:\(ownerName)"

            guard
                frame.height <= 40,
                !windowName.hasPrefix("PABar."),
                belongsToManagedMenuBarReplica(frame, context: replicaContext)
            else { return nil }

            return WindowMetadata(
                windowID: windowID,
                windowName: windowName,
                ownerName: ownerName,
                ownerBundleIdentifier: ownerBundleIdentifier,
                ownerPID: ownerPID,
                frame: frame,
                accessibilityIdentity: accessibilityIdentity(
                    frame: frame,
                    windowID: windowID,
                    windowName: windowName,
                    ownerPID: ownerPID
                )
            )
        }
        let activeDisplayCount = max(NSScreen.screens.count, 1)
        return MenuBarMetadataSnapshot(
            metadata: metadata,
            hasCompleteReplicaCoverage: activeDisplayCount == 1 ||
                replicaContext?.hasCompleteCoverage == true
        )
    }

    /// A status item receives one WindowServer window per active menu bar.
    /// Treating those replicas as independent items duplicates every card on
    /// multi-display Macs and leaves the non-primary copy unnamed. Use our
    /// own control/divider replicas as anchors and expose one canonical copy:
    /// the copy belonging to the system's primary display.
    private func menuBarReplicaContext(
        from rawList: [[String: Any]]
    ) -> MenuBarReplicaContext? {
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

        func namedFrames(_ name: String) -> [CGRect] {
            rawList.compactMap { info in
                guard
                    (info[kCGWindowLayer as String] as? Int) == statusLayer,
                    (info[kCGWindowName as String] as? String) == name,
                    let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                    let frame = CGRect(dictionaryRepresentation: bounds),
                    frame.width > 0,
                    frame.height > 0
                else { return nil }
                return frame
            }
        }

        let controlFrames = namedFrames("PABar.Control")
        guard !controlFrames.isEmpty else { return nil }
        let dividerFrames = namedFrames("PABar.HiddenDivider")
        let displayBoundsByID = NSScreen.screens.reduce(
            into: [CGDirectDisplayID: CGRect]()
        ) { result, screen in
            guard let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID else { return }
            result[displayID] = CGDisplayBounds(displayID)
        }
        let primaryDisplayID = CGMainDisplayID()
        let primaryDisplayBounds = displayBoundsByID[primaryDisplayID]
            ?? CGDisplayBounds(primaryDisplayID)

        let anchors = controlFrames.map { controlFrame in
            let displayBounds = displayBoundsByID.values.first {
                $0.insetBy(dx: -2, dy: -2).contains(controlFrame.center)
            }
            // Resident menu extras intentionally sit between the divider and
            // PABar.Control. Pair the nearest divider on the same display,
            // rather than requiring the two anchor windows to be adjacent.
            let dividerFrame = dividerFrames
                .filter {
                    guard
                        abs($0.height - controlFrame.height) <= 1.5,
                        abs($0.midY - controlFrame.midY) <= 1.5,
                        $0.maxX <= controlFrame.minX + 3
                    else { return false }

                    guard let displayBounds else { return true }
                    return $0.maxX >= displayBounds.minX - 3 &&
                        $0.maxX <= displayBounds.maxX + 3
                }
                .min { lhs, rhs in
                    abs(lhs.maxX - controlFrame.minX) <
                        abs(rhs.maxX - controlFrame.minX)
                }
            return MenuBarReplicaAnchor(
                controlFrame: controlFrame,
                dividerFrame: dividerFrame,
                displayBounds: displayBounds
            )
        }

        let preferredIndex = anchors.indices.first {
            anchors[$0].displayBounds?.insetBy(dx: -2, dy: -2)
                .contains(primaryDisplayBounds.center) == true
        } ?? anchors.indices.min { lhs, rhs in
            abs(anchors[lhs].controlFrame.midX - primaryDisplayBounds.midX) <
                abs(anchors[rhs].controlFrame.midX - primaryDisplayBounds.midX)
        } ?? anchors.startIndex

        let observedMenuBarDisplayBounds = displayBoundsByID.values.filter { displayBounds in
            rawList.contains { info in
                guard
                    (info[kCGWindowLayer as String] as? Int) == statusLayer,
                    let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                    let frame = CGRect(dictionaryRepresentation: bounds),
                    frame.width > 0,
                    frame.height > 0,
                    frame.height <= 40
                else { return false }
                return displayBounds.insetBy(dx: -2, dy: -2)
                    .contains(frame.center)
            }
        }
        let expectedDisplayBounds = observedMenuBarDisplayBounds.isEmpty
            ? [primaryDisplayBounds]
            : observedMenuBarDisplayBounds
        let hasCompleteCoverage = expectedDisplayBounds.allSatisfy { displayBounds in
            anchors.filter {
                $0.dividerFrame != nil && $0.displayBounds == displayBounds
            }.count == 1
        }

        return MenuBarReplicaContext(
            anchors: anchors,
            preferredIndex: preferredIndex,
            primaryDisplayBounds: primaryDisplayBounds,
            hasCompleteCoverage: hasCompleteCoverage
        )
    }

    private func belongsToManagedMenuBarReplica(
        _ frame: CGRect,
        context: MenuBarReplicaContext?
    ) -> Bool {
        guard let context else {
            // Before PABar installs its anchors, all normal menu extras are
            // still on-screen. Keep only the primary display's copy.
            if NSScreen.screens.contains(where: {
                guard let displayID = $0.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")
                ] as? CGDirectDisplayID else { return false }
                return CGDisplayBounds(displayID)
                    .insetBy(dx: -2, dy: -2)
                    .contains(frame.center)
            }) {
                return contextPrimaryDisplayBounds().insetBy(dx: -2, dy: -2)
                    .contains(frame.center)
            }
            // Preserve crash-recovery visibility for an already displaced
            // item until the divider anchors are installed on the next pass.
            return true
        }

        let containingAnchorIndices = context.anchors.indices.filter { index in
            context.anchors[index].displayBounds?
                .insetBy(dx: -2, dy: -2)
                .contains(frame.center) == true
        }
        if let containingIndex = containingAnchorIndices.first {
            return containingIndex == context.preferredIndex
        }

        // Off-screen collected replicas can only be attributed through their
        // per-display divider. If WindowServer has not published every anchor
        // in this frame, excluding them is safer than briefly presenting the
        // secondary display's copies as new menu items. The refresh path waits
        // for two complete, matching snapshots before publishing anything.
        guard context.hasCompleteCoverage else { return false }

        let nearestDividerIndex = context.anchors.indices
            .filter { context.anchors[$0].dividerFrame != nil }
            .min { lhs, rhs in
                replicaDistance(
                    from: frame,
                    to: context.anchors[lhs]
                ) < replicaDistance(
                    from: frame,
                    to: context.anchors[rhs]
                )
            }
        if let nearestDividerIndex {
            return nearestDividerIndex == context.preferredIndex
        }

        return abs(
            frame.height - context.anchors[context.preferredIndex].controlFrame.height
        ) <= 1.5
    }

    private func replicaDistance(
        from frame: CGRect,
        to anchor: MenuBarReplicaAnchor
    ) -> CGFloat {
        guard let dividerFrame = anchor.dividerFrame else {
            return .greatestFiniteMagnitude
        }
        let heightPenalty = abs(frame.height - anchor.controlFrame.height) * 10_000
        return heightPenalty + abs(frame.maxX - dividerFrame.minX)
    }

    private func contextPrimaryDisplayBounds() -> CGRect {
        CGDisplayBounds(CGMainDisplayID())
    }

    private func isOutsideVisibleScreens(_ frame: CGRect) -> Bool {
        !NSScreen.screens.contains { $0.frame.intersects(frame) }
    }

    private func displayName(for metadata: WindowMetadata, stableIdentity: String) -> String {
        let names = [
            "WiFi": "Wi‑Fi",
            "Bluetooth": "蓝牙",
            "Battery": "电池",
            "Clock": "时钟",
            "FocusModes": "专注模式",
            "Siri": "Siri",
            "BentoBox-0": "控制中心"
        ]
        if let mapped = names[metadata.windowName] { return mapped }

        if let observation = preDividerMenuExtraCandidates[metadata.windowID],
           observation.matches(metadata),
           let candidateName = friendlyDisplayName(for: observation.candidate),
           (isDisplayNameCompatible(candidateName, with: metadata.windowName) ||
            isPlaceholderWindowName(metadata.windowName)) {
            rememberConfirmedDisplayName(
                candidateName,
                for: stableIdentity,
                metadata: metadata,
                candidate: observation.candidate
            )
            return candidateName
        }

        if let alias = persistedMenuExtraAlias(for: metadata),
           (isDisplayNameCompatible(alias.displayName, with: metadata.windowName) ||
            isPlaceholderWindowName(metadata.windowName)) {
            rememberConfirmedDisplayName(
                alias.displayName,
                for: stableIdentity,
                metadata: metadata,
                candidateBundleIdentifier: alias.candidateBundleIdentifier,
                candidateProcessIdentifier: alias.candidateProcessIdentifier
            )
            return alias.displayName
        }

        if let candidate = currentDuplicateApplicationNamePairs[metadata.windowID],
           let candidateName = friendlyDisplayName(for: candidate),
           isPlaceholderWindowName(metadata.windowName) {
            rememberConfirmedDisplayName(
                candidateName,
                for: stableIdentity,
                metadata: metadata,
                candidate: candidate
            )
            return candidateName
        }

        if let candidate = matchingMenuExtraCandidate(for: metadata),
           let candidateName = friendlyDisplayName(for: candidate),
           (isDisplayNameCompatible(candidateName, with: metadata.windowName) ||
            isPlaceholderWindowName(metadata.windowName)) {
            rememberConfirmedDisplayName(
                candidateName,
                for: stableIdentity,
                metadata: metadata,
                candidate: candidate
            )
            return candidateName
        }

        if let confirmedName = confirmedDisplayName(
            for: metadata,
            stableIdentity: stableIdentity
        ) {
            return confirmedName
        }

        if !isPlaceholderWindowName(metadata.windowName) {
            rememberConfirmedDisplayName(
                metadata.windowName,
                for: stableIdentity
            )
            return metadata.windowName
        }

        if let accessibilityTitle = accessibilityTitle(from: stableIdentity),
           !isPlaceholderWindowName(accessibilityTitle) {
            rememberConfirmedDisplayName(
                accessibilityTitle,
                for: stableIdentity
            )
            return accessibilityTitle
        }

        if !isPlaceholderWindowName(metadata.ownerName) {
            rememberConfirmedDisplayName(
                metadata.ownerName,
                for: stableIdentity
            )
            return metadata.ownerName
        }

        if let confirmedName = confirmedDisplayNames[stableIdentity],
           Self.isMeaningfulDisplayName(confirmedName) {
            return confirmedName
        }

        if let persistedName = persistedDisplayNames[stableIdentity],
           isPersistedDisplayNameCompatible(
               persistedName,
               with: metadata,
               stableIdentity: stableIdentity
           ) {
            return persistedName
        }
        return "系统项目"
    }

    private func isPlaceholderWindowName(_ name: String) -> Bool {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return true }
        if ["系统项目", "菜单栏项目", "Item-0", "控制中心", "Control Center"].contains(normalized) {
            return true
        }
        if normalized.hasPrefix("owner:") || normalized.contains("window=") {
            return true
        }
        let looksLikeBundleIdentifier = normalized.split(separator: ".").count >= 2 &&
            normalized.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
        return looksLikeBundleIdentifier
    }

    private func isDisplayNameCompatible(
        _ displayName: String,
        with windowName: String
    ) -> Bool {
        guard windowName != "Item-0" else { return true }
        let foldedDisplayName = displayName
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
        let foldedWindowName = windowName
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
        return !foldedDisplayName.isEmpty &&
            !foldedWindowName.isEmpty &&
            (foldedWindowName.contains(foldedDisplayName) ||
             foldedDisplayName.contains(foldedWindowName))
    }

    private func isPersistedDisplayNameCompatible(
        _ displayName: String,
        with metadata: WindowMetadata,
        stableIdentity: String
    ) -> Bool {
        if !isPlaceholderWindowName(metadata.windowName),
           !isDisplayNameCompatible(displayName, with: metadata.windowName) {
            return false
        }
        if let accessibilityTitle = accessibilityTitle(from: stableIdentity),
           !isPlaceholderWindowName(accessibilityTitle),
           !isDisplayNameCompatible(displayName, with: accessibilityTitle) {
            return false
        }
        return true
    }

    private func rememberConfirmedDisplayName(
        _ name: String,
        for identity: String,
        metadata: WindowMetadata? = nil,
        candidate: MenuExtraDisplayCandidate? = nil,
        candidateBundleIdentifier: String? = nil,
        candidateProcessIdentifier: pid_t? = nil
    ) {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !normalized.isEmpty,
            normalized != "系统项目",
            normalized != "Item-0",
            !normalized.hasPrefix("owner:")
            else { return }
        confirmedDisplayNames[identity] = normalized

        if Self.isPersistableNameIdentity(identity),
           persistedDisplayNames[identity] != normalized {
            persistedDisplayNames[identity] = normalized
            flushPersistedDisplayNames()
        }

        guard
            let metadata,
            let bundleIdentifier = candidate?.bundleIdentifier ?? candidateBundleIdentifier,
            let processIdentifier = candidate?.processIdentifier ?? candidateProcessIdentifier,
            !bundleIdentifier.isEmpty,
            processIdentifier > 0
        else { return }
        confirmedDisplayNameObservations[metadata.windowID] = ConfirmedDisplayNameObservation(
            displayName: normalized,
            windowID: metadata.windowID,
            ownerBundleIdentifier: metadata.ownerBundleIdentifier,
            windowName: metadata.windowName,
            ownerPID: metadata.ownerPID,
            height: metadata.frame.height,
            candidateBundleIdentifier: bundleIdentifier,
            candidateProcessIdentifier: processIdentifier
        )
    }

    private func confirmedDisplayName(
        for metadata: WindowMetadata,
        stableIdentity: String
    ) -> String? {
        guard
            let exact = confirmedDisplayNames[stableIdentity],
            let observation = confirmedDisplayNameObservations[metadata.windowID],
            observation.displayName == exact,
            observation.matches(metadata)
        else { return nil }

        let candidateMatches = menuExtraDisplayCandidates.filter {
            $0.bundleIdentifier == observation.candidateBundleIdentifier &&
                $0.processIdentifier == observation.candidateProcessIdentifier
        }
        return candidateMatches.count == 1 ? exact : nil
    }

    private static func isMeaningfulDisplayName(_ name: String) -> Bool {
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

    private static func isPersistableNameIdentity(_ identity: String) -> Bool {
        identity.contains("|ax=") &&
            !identity.contains("|size=") &&
            !identity.contains("|slot=")
    }

    private func flushPersistedDisplayNames() {
        let trimmed = persistedDisplayNames
            .filter { Self.isPersistableNameIdentity($0.key) && Self.isMeaningfulDisplayName($0.value) }
            .sorted { $0.key < $1.key }
            .suffix(Self.maximumPersistedDisplayNames)
            .reduce(into: [:]) { result, entry in
                result[entry.key] = entry.value
            }
        persistedDisplayNames = trimmed
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        UserDefaults.standard.set(data, forKey: Self.persistedDisplayNamesKey)
    }

    private func matchingMenuExtraCandidate(for metadata: WindowMetadata) -> MenuExtraDisplayCandidate? {
        guard
            !isFrameInAuxiliaryTopRightArea(metadata.frame) ||
                fixedMenuExtraAccessibilityIdentity(for: metadata.windowName) != nil
        else {
            // The complete discovery pass already performed the one-to-one
            // safe PID pairing. Do not reintroduce a candidate that was
            // rejected as ambiguous through a singleton lookup here.
            return nil
        }
        guard let hitPID = accessibilityHitPID(at: metadata.frame) else { return nil }
        let matches = menuExtraDisplayCandidates.filter {
            frameMatchesMenuExtraCandidate($0, frame: metadata.frame) &&
                $0.processIdentifier == hitPID
        }
        guard matches.count == 1 else { return nil }
        return matches.first
    }

    private func frameMatchesMenuExtraCandidate(
        _ candidate: MenuExtraDisplayCandidate,
        metadata: WindowMetadata
    ) -> Bool {
        frameMatchesMenuExtraCandidate(candidate, frame: metadata.frame)
    }

    private func frameMatchesMenuExtraCandidate(
        _ candidate: MenuExtraDisplayCandidate,
        frame: CGRect
    ) -> Bool {
        let candidateIsNarrower = frame.width - candidate.frame.width
        let candidateIsShorter = frame.height - candidate.frame.height
        return abs(candidate.frame.midX - frame.midX) <= 2.5 &&
            abs(candidate.frame.midY - frame.midY) <= 3 &&
            candidateIsNarrower <= 17 &&
            candidateIsNarrower >= -2.5 &&
            candidateIsShorter <= 8 &&
            candidateIsShorter >= -2.5
    }

    private func accessibilityHitPID(at frame: CGRect) -> pid_t? {
        guard let element = systemWideElement(at: frame.center) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }

    private func genericMenuExtraAliasKey(for metadata: WindowMetadata) -> String {
        // WindowID is an ephemeral cache discriminator only. It is never
        // written to a proxy/pin identity, and a tuple/PID check below still
        // has to pass before this entry can be reused.
        "windowID=\(metadata.windowID)"
    }

    private func persistedMenuExtraAlias(for metadata: WindowMetadata) -> PersistedMenuExtraAlias? {
        let key = genericMenuExtraAliasKey(for: metadata)
        guard let alias = persistedMenuExtraAliases[key] else { return nil }
        guard
            alias.observedWindowID == metadata.windowID,
            alias.ownerBundleIdentifier == metadata.ownerBundleIdentifier,
            alias.windowName == metadata.windowName,
            alias.ownerPID == metadata.ownerPID,
            abs(alias.height - metadata.frame.height) < 0.5
        else {
            return nil
        }

        let candidates = menuExtraDisplayCandidates.filter {
            $0.bundleIdentifier == alias.candidateBundleIdentifier &&
                $0.processIdentifier == alias.candidateProcessIdentifier
        }
        guard candidates.count == 1 else { return nil }
        guard
            let candidate = candidates.first,
            durableCandidateAccessibilityIdentity(candidate) == alias.accessibilityIdentity
        else {
            persistedMenuExtraAliases.removeValue(forKey: key)
            flushPersistedMenuExtraAliases()
            return nil
        }
        guard
            alias.verification == "safe-hit" ||
                alias.verification == "strict-ax" ||
                alias.verification == "bundle-glyph"
        else {
            persistedMenuExtraAliases.removeValue(forKey: key)
            flushPersistedMenuExtraAliases()
            return nil
        }

        if alias.verification == "bundle-glyph" {
            let currentPair = verifiedEnclosingApplicationGlyphPairs(
                for: menuBarWindowMetadata()
            )[metadata.windowID]
            guard
                currentPair?.bundleIdentifier == alias.candidateBundleIdentifier,
                currentPair?.processIdentifier == alias.candidateProcessIdentifier
            else {
                persistedMenuExtraAliases.removeValue(forKey: key)
                flushPersistedMenuExtraAliases()
                return nil
            }
        }

        if alias.verification != "bundle-glyph",
           isFrameInAuxiliaryTopRightArea(metadata.frame),
           accessibilityHitPID(at: metadata.frame) != alias.candidateProcessIdentifier {
            // A recycled WindowID or stale AX frame must not survive a
            // trustworthy safe-side hit and reappear after collapse.
            persistedMenuExtraAliases.removeValue(forKey: key)
            flushPersistedMenuExtraAliases()
            return nil
        }
        return alias
    }

    private func persistMenuExtraAlias(
        _ candidate: MenuExtraDisplayCandidate,
        metadata: WindowMetadata
    ) {
        guard
            let accessibilityIdentity = durableCandidateAccessibilityIdentity(candidate),
            let displayName = friendlyDisplayName(for: candidate),
            !displayName.isEmpty
        else {
            return
        }
        let verification: String
        if isFrameInAuxiliaryTopRightArea(metadata.frame),
           accessibilityHitPID(at: metadata.frame) == candidate.processIdentifier {
            verification = "safe-hit"
        } else if candidate.accessibilityIdentity?.hasPrefix("identifier:") == true ||
                    candidate.accessibilityIdentity?.hasPrefix("description:") == true {
            verification = "strict-ax"
        } else if candidate.usesEnclosingApplicationIdentity,
                  currentEnclosingApplicationGlyphPairs[metadata.windowID].map({
                      $0.processIdentifier == candidate.processIdentifier &&
                          $0.bundleIdentifier == candidate.bundleIdentifier
                  }) == true {
            verification = "bundle-glyph"
        } else {
            return
        }
        let key = genericMenuExtraAliasKey(for: metadata)
        var conflictingKeys: [String] = []
        for (existingKey, alias) in persistedMenuExtraAliases {
            guard
                existingKey != key,
                alias.candidateBundleIdentifier == candidate.bundleIdentifier,
                alias.candidateProcessIdentifier == candidate.processIdentifier,
                alias.accessibilityIdentity == accessibilityIdentity
            else { continue }
            conflictingKeys.append(existingKey)
        }
        var didChange = !conflictingKeys.isEmpty
        for conflictingKey in conflictingKeys {
            guard let removedAlias = persistedMenuExtraAliases.removeValue(forKey: conflictingKey) else {
                continue
            }
            confirmedDisplayNameObservations.removeValue(
                forKey: removedAlias.observedWindowID
            )
            let identityMarker = "|ax=\(removedAlias.accessibilityIdentity)"
            confirmedDisplayNames = confirmedDisplayNames.filter {
                !$0.key.contains(identityMarker)
            }
        }
        let newAlias = PersistedMenuExtraAlias(
            observedWindowID: metadata.windowID,
            ownerBundleIdentifier: metadata.ownerBundleIdentifier,
            windowName: metadata.windowName,
            ownerPID: metadata.ownerPID,
            width: metadata.frame.width,
            height: metadata.frame.height,
            candidateBundleIdentifier: candidate.bundleIdentifier,
            candidateProcessIdentifier: candidate.processIdentifier,
            displayName: displayName,
            accessibilityIdentity: accessibilityIdentity,
            verification: verification
        )
        if persistedMenuExtraAliases[key] != newAlias {
            persistedMenuExtraAliases[key] = newAlias
            didChange = true
        }
        if persistedMenuExtraAliases.count > Self.maximumPersistedMenuExtraAliases {
            let removableKeys = persistedMenuExtraAliases.keys
                .filter { $0 != key }
                .sorted()
            for staleKey in removableKeys.prefix(
                persistedMenuExtraAliases.count - Self.maximumPersistedMenuExtraAliases
            ) {
                persistedMenuExtraAliases.removeValue(forKey: staleKey)
                didChange = true
            }
        }
        if didChange {
            flushPersistedMenuExtraAliases()
        }
        rememberConfirmedDisplayName(
            displayName,
            for: "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)|ax=\(accessibilityIdentity)",
            metadata: metadata,
            candidate: candidate
        )
    }

    private func flushPersistedMenuExtraAliases() {
        guard let data = try? JSONEncoder().encode(persistedMenuExtraAliases) else {
            return
        }
        UserDefaults.standard.set(data, forKey: Self.persistedMenuExtraAliasesKey)
    }

    private func durableCandidateAccessibilityIdentity(
        _ candidate: MenuExtraDisplayCandidate
    ) -> String? {
        if let accessibilityIdentity = candidate.accessibilityIdentity,
           !accessibilityIdentity.hasPrefix("title:") {
            return accessibilityIdentity
        }

        let bundleIdentifier = candidate.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !bundleIdentifier.isEmpty,
            menuExtraDisplayCandidates.filter({ $0.bundleIdentifier == bundleIdentifier }).count == 1
        else {
            return candidate.accessibilityIdentity
        }
        return "bundle:\(bundleIdentifier)"
    }

    private func refreshMenuExtraAXOwnerPIDs(for metadata: [WindowMetadata]) {
        let safePairs = verifiedSafeRightMenuExtraPairs(for: metadata)
        var refreshed: [CGWindowID: pid_t] = [:]
        for entry in metadata {
            if let candidate = safePairs[entry.windowID] {
                refreshed[entry.windowID] = candidate.processIdentifier
            } else if let candidate = currentDuplicateApplicationNamePairs[
                entry.windowID
            ] {
                refreshed[entry.windowID] = candidate.processIdentifier
            } else if let candidate = matchingMenuExtraCandidate(for: entry) {
                refreshed[entry.windowID] = candidate.processIdentifier
            } else if
                    let preDividerObservation = preDividerMenuExtraCandidates[entry.windowID],
                    let cachedIdentity = sessionIdentityCache[entry.windowID],
                    cachedIdentity.matches(entry),
                    durableCandidateAccessibilityIdentity(preDividerObservation.candidate) != nil,
                    preDividerObservation.matches(entry)
            {
                // The app-owned AX tree can retain the pre-divider frame for
                // one reflow turn. Keep its PID only when the same ephemeral
                // WindowID still matches the cached owner/window/size tuple;
                // a recycled ID cannot inherit the route.
                refreshed[entry.windowID] = preDividerObservation.candidate.processIdentifier
            }
        }
        menuExtraAXOwnerPIDs = refreshed
    }

    private func friendlyDisplayName(for candidate: MenuExtraDisplayCandidate) -> String? {
        let applicationName = candidate.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = candidate.itemDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = candidate.itemTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let help = candidate.itemHelp?.trimmingCharacters(in: .whitespacesAndNewlines)

        if candidate.bundleIdentifier == "com.apple.TextInputMenuAgent",
           let description, !description.isEmpty {
            return description
        }

        if candidate.bundleIdentifier == "com.setapp.DesktopClient.SetappLauncher" {
            return "Setapp"
        }

        if !applicationName.isEmpty,
           applicationName != "控制中心",
           applicationName != "Control Center" {
            if applicationName.hasSuffix("Helper") {
                let trimmed = String(applicationName.dropLast("Helper".count))
                if !trimmed.isEmpty { return trimmed }
            }
            return applicationName
        }

        if let description, !description.isEmpty {
            return description.components(separatedBy: "，").first ?? description
        }
        if let title, !title.isEmpty { return title }
        if let help, !help.isEmpty {
            return help.components(separatedBy: "，").first ?? help
        }
        return nil
    }

    private func accessibilityTitle(from stableIdentity: String) -> String? {
        let marker = "|ax=title:"
        guard let markerRange = stableIdentity.range(of: marker) else { return nil }
        let remainder = stableIdentity[markerRange.upperBound...]
        let title = remainder.split(separator: "|", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title, !title.isEmpty else { return nil }
        return title
    }

    private func stableIdentityBase(for metadata: WindowMetadata) -> String {
        if let knownIdentity = fixedMenuExtraAccessibilityIdentity(
            for: metadata.windowName
        ) {
            return "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)|ax=\(knownIdentity)"
        }

        // A same-window reflow may change the hosted width, so an exact
        // WindowID cache hit may ignore width. Never use that relaxed tuple
        // to bridge one Item-0 slot to another slot, though: all hosted slots
        // share the Control Center owner/window/height tuple.
        if let exact = sessionIdentityCache[metadata.windowID],
           exact.matches(metadata) {
            return exact.identity
        }
        if metadata.windowName == "Item-0" {
            return uncachedStableIdentityBase(for: metadata)
        }

        // Explicit native names can be re-associated only with a tight size
        // tuple. This path is intentionally unavailable to hosted Item-0.
        let matchingIdentities: Set<String> = Set(
            sessionIdentityCache.values
                .filter {
                    $0.matches(metadata) &&
                        abs($0.width - metadata.frame.width) < 2.5
                }
                .map(\.identity)
        )
        if matchingIdentities.count == 1, let identity = matchingIdentities.first {
            return identity
        }
        return uncachedStableIdentityBase(for: metadata)
    }

    private func uncachedStableIdentityBase(for metadata: WindowMetadata) -> String {
        if let knownIdentity = fixedMenuExtraAccessibilityIdentity(
            for: metadata.windowName
        ) {
            return "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)|ax=\(knownIdentity)"
        }

        if let observation = preDividerMenuExtraCandidates[metadata.windowID],
           observation.matches(metadata),
           let candidateName = friendlyDisplayName(for: observation.candidate),
           (isDisplayNameCompatible(candidateName, with: metadata.windowName) ||
            isPlaceholderWindowName(metadata.windowName)),
           let accessibilityIdentity = durableCandidateAccessibilityIdentity(observation.candidate) {
            let windowName = observation.windowName == "Item-0"
                ? metadata.windowName
                : observation.windowName
            return "\(metadata.ownerBundleIdentifier)|window=\(windowName)|ax=\(accessibilityIdentity)"
        }
        if let alias = persistedMenuExtraAlias(for: metadata),
           (isDisplayNameCompatible(alias.displayName, with: metadata.windowName) ||
            isPlaceholderWindowName(metadata.windowName)) {
            return "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)|ax=\(alias.accessibilityIdentity)"
        }
        if let candidate = matchingMenuExtraCandidate(for: metadata),
           let accessibilityIdentity = durableCandidateAccessibilityIdentity(candidate) {
            return "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)|ax=\(accessibilityIdentity)"
        }
        if let accessibilityIdentity = metadata.accessibilityIdentity {
            return "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)|ax=\(accessibilityIdentity)"
        }
        return "\(metadata.ownerBundleIdentifier)|window=\(metadata.windowName)"
    }

    private func stableIdentitySizeBase(for metadata: WindowMetadata) -> String {
        let width = Int((metadata.frame.width * 10).rounded())
        let height = Int((metadata.frame.height * 10).rounded())
        return "\(stableIdentityBase(for: metadata))|size=\(width)x\(height)"
    }

    func stableIdentity(for item: CapturedMenuBarItem) -> String {
        // Re-run the complete multiplicity calculation at the live position.
        // A raw AX title/identifier is not enough: several hosted Item-0
        // windows can expose the same title, in which case discovery returns
        // a size/slot-qualified identity that the persistence layer rejects.
        return discoverMenuBarItems()
            .first(where: { $0.id == item.id })?
            .stableIdentity ?? item.stableIdentity
    }

    private func accessibilityIdentity(
        frame: CGRect,
        windowID: CGWindowID,
        windowName: String,
        ownerPID: pid_t
    ) -> String? {
        guard isFrameOnScreen(frame) else { return nil }

        let systemWide = AXUIElementCreateSystemWide()
        var hitElement: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            systemWide,
            Float(frame.midX),
            Float(frame.midY),
            &hitElement
        ) == .success, let hitElement else {
            return nil
        }

        let frameCandidates = menuExtraDisplayCandidates.filter {
            frameMatchesMenuExtraCandidate($0, frame: frame)
        }
        // A hosted Item-0 must never inherit the foreground application's
        // left-menu identity. It may use only a same-WindowID observation
        // already validated by the pre-divider/safe-slot association path.
        // Explicitly named native windows retain the ordinary frame/owner
        // fallback because their window name is already authoritative.
        var allowedPIDs: Set<pid_t> = []
        if windowName == "Item-0" {
            guard
                let observation = preDividerMenuExtraCandidates[windowID],
                observation.ownerPID == ownerPID,
                abs(observation.height - frame.height) < 0.5
            else { return nil }
            allowedPIDs.insert(observation.candidate.processIdentifier)
        } else if frameCandidates.isEmpty {
            allowedPIDs.insert(ownerPID)
        } else if frameCandidates.count == 1, let candidate = frameCandidates.first {
            allowedPIDs.insert(candidate.processIdentifier)
        }
        if windowName != "Item-0",
           let observation = preDividerMenuExtraCandidates[windowID],
           observation.ownerPID == ownerPID,
           abs(observation.height - frame.height) < 0.5 {
            allowedPIDs.insert(observation.candidate.processIdentifier)
        }

        var hitPID: pid_t = 0
        guard
            AXUIElementGetPid(hitElement, &hitPID) == .success,
            allowedPIDs.contains(hitPID)
        else {
            return nil
        }

        var candidate = hitElement
        for _ in 0..<5 {
            if let identifier = stringAttribute(candidate, kAXIdentifierAttribute as CFString) {
                return "identifier:\(identifier)"
            }
            if let title = stringAttribute(candidate, kAXTitleAttribute as CFString) {
                return "title:\(title)"
            }

            var parentValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                candidate,
                kAXParentAttribute as CFString,
                &parentValue
            ) == .success,
            let parentValue,
            CFGetTypeID(parentValue) == AXUIElementGetTypeID()
            else {
                break
            }
            candidate = unsafeDowncast(parentValue, to: AXUIElement.self)
        }

        return nil
    }

    nonisolated private static func scanMenuExtraDisplayCandidates(
        _ applications: [MenuExtraApplicationSnapshot]
    ) -> [MenuExtraDisplayCandidate] {
        let collector = MenuExtraCandidateCollector()

        DispatchQueue.concurrentPerform(iterations: applications.count) { index in
            let application = applications[index]
            let root = AXUIElementCreateApplication(application.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.15)

            guard
                let rawMenuBar = accessibilityValue(root, kAXExtrasMenuBarAttribute as CFString),
                CFGetTypeID(rawMenuBar) == AXUIElementGetTypeID()
            else {
                return
            }

            let menuBar = unsafeDowncast(rawMenuBar, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(menuBar, 0.15)
            var localCandidates: [MenuExtraDisplayCandidate] = []

            if let rawChildren = accessibilityValue(menuBar, kAXChildrenAttribute as CFString),
               let children = rawChildren as? NSArray {
                for value in children {
                    let object = value as AnyObject
                    guard CFGetTypeID(object) == AXUIElementGetTypeID() else { continue }
                    let child = unsafeDowncast(object, to: AXUIElement.self)
                    AXUIElementSetMessagingTimeout(child, 0.15)
                    guard let frame = accessibilityFrame(of: child), frame.width > 0 else { continue }

                    localCandidates.append(MenuExtraDisplayCandidate(
                        frame: frame,
                        processIdentifier: application.processIdentifier,
                        applicationName: application.localizedName,
                        bundleIdentifier: application.bundleIdentifier,
                        bundleURL: application.bundleURL,
                        usesEnclosingApplicationIdentity:
                            application.usesEnclosingApplicationIdentity,
                        accessibilityIdentity: accessibilityIdentity(of: child),
                        itemTitle: accessibilityString(child, kAXTitleAttribute as CFString),
                        itemDescription: accessibilityString(child, kAXDescriptionAttribute as CFString),
                        itemHelp: accessibilityString(child, kAXHelpAttribute as CFString)
                    ))
                }
            }

            if localCandidates.isEmpty, let frame = accessibilityFrame(of: menuBar), frame.width > 0 {
                localCandidates.append(MenuExtraDisplayCandidate(
                    frame: frame,
                    processIdentifier: application.processIdentifier,
                    applicationName: application.localizedName,
                    bundleIdentifier: application.bundleIdentifier,
                    bundleURL: application.bundleURL,
                    usesEnclosingApplicationIdentity:
                        application.usesEnclosingApplicationIdentity,
                    accessibilityIdentity: nil,
                    itemTitle: nil,
                    itemDescription: nil,
                    itemHelp: nil
                ))
            }

            collector.append(contentsOf: localCandidates)
        }

        return collector.snapshot()
    }

    nonisolated private static func accessibilityValue(
        _ element: AXUIElement,
        _ attribute: CFString
    ) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value
    }

    nonisolated private static func accessibilityString(
        _ element: AXUIElement,
        _ attribute: CFString
    ) -> String? {
        accessibilityValue(element, attribute) as? String
    }

    nonisolated private static func accessibilityIdentity(of element: AXUIElement) -> String? {
        if let identifier = accessibilityString(element, kAXIdentifierAttribute as CFString),
           let normalizedIdentifier = identifier.split(whereSeparator: \.isNewline).first,
           !normalizedIdentifier.isEmpty {
            return "identifier:\(normalizedIdentifier)"
        }
        if let title = accessibilityString(element, kAXTitleAttribute as CFString),
           let normalizedTitle = title.split(whereSeparator: \.isNewline).first,
           !normalizedTitle.isEmpty {
            return "title:\(normalizedTitle)"
        }
        if let description = accessibilityString(element, kAXDescriptionAttribute as CFString),
           let normalizedDescription = description.split(whereSeparator: \.isNewline).first,
           !normalizedDescription.isEmpty {
            return "description:\(normalizedDescription)"
        }
        return nil
    }

    nonisolated private static func accessibilityFrame(of element: AXUIElement) -> CGRect? {
        guard
            let rawPosition = accessibilityValue(element, kAXPositionAttribute as CFString),
            let rawSize = accessibilityValue(element, kAXSizeAttribute as CFString),
            CFGetTypeID(rawPosition) == AXValueGetTypeID(),
            CFGetTypeID(rawSize) == AXValueGetTypeID()
        else {
            return nil
        }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard
            AXValueGetValue(unsafeDowncast(rawPosition, to: AXValue.self), .cgPoint, &position),
            AXValueGetValue(unsafeDowncast(rawSize, to: AXValue.self), .cgSize, &size)
        else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private func stringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
            let value = value as? String,
            value.isEmpty == false
        else {
            return nil
        }
        return value
    }

    private func templateSymbol(_ name: String, description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        image?.isTemplate = true
        return image
    }

    private func hasVisibleContent(_ image: NSImage) -> Bool {
        guard
            let data = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: data),
            bitmap.pixelsWide > 0,
            bitmap.pixelsHigh > 0
        else { return false }

        var minAlpha = CGFloat(1)
        var maxAlpha = CGFloat(0)
        var minBrightness = CGFloat(1)
        var maxBrightness = CGFloat(0)

        let xStride = max(bitmap.pixelsWide / 20, 1)
        let yStride = max(bitmap.pixelsHigh / 20, 1)
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: yStride) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: xStride) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                minAlpha = min(minAlpha, color.alphaComponent)
                maxAlpha = max(maxAlpha, color.alphaComponent)
                let brightness = (color.redComponent + color.greenComponent + color.blueComponent) / 3
                minBrightness = min(minBrightness, brightness)
                maxBrightness = max(maxBrightness, brightness)
            }
        }

        return maxAlpha > 0.08 &&
            (maxAlpha - minAlpha > 0.05 || maxBrightness - minBrightness > 0.05)
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
