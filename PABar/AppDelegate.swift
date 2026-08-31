import AppKit
import Carbon.HIToolbox
import Combine
import Darwin
import SwiftUI

private enum PABarApplicationIdentity {
    static let bundleIdentifier = "dev.polarisatlas.pabar"
    static let legacyBundleIdentifiers = ["dev.three33.PABar"]
    private static let defaultsMigrationKey = "PABar.DidMigrateLegacyDefaults.v1"

    static func migrateLegacyUserDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: defaultsMigrationKey) == nil else { return }

        for legacyBundleIdentifier in legacyBundleIdentifiers {
            guard let legacyValues = defaults.persistentDomain(
                forName: legacyBundleIdentifier
            ) else { continue }

            for (key, value) in legacyValues where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }

        defaults.set(true, forKey: defaultsMigrationKey)
    }
}

private final class HoverTrackingOwner: NSObject {
    var onMouseEntered: (() -> Void)?
    var onMouseExited: (() -> Void)?
    var onMouseMoved: (() -> Void)?

    @objc(mouseEntered:)
    func handleMouseEntered(_ event: NSEvent) {
        onMouseEntered?()
    }

    @objc(mouseExited:)
    func handleMouseExited(_ event: NSEvent) {
        onMouseExited?()
    }

    @objc(mouseMoved:)
    func handleMouseMoved(_ event: NSEvent) {
        onMouseMoved?()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private enum SystemItemDestination {
        case visible
        case collected
        case hidden
    }

    private struct HoverWindowCandidate {
        let id: CGWindowID
        let frame: CGRect
        let ownerPID: pid_t
        let isOnScreen: Bool

        var hasNormalFrame: Bool {
            frame.width <= 100 && frame.height <= 40
        }
    }

    private struct StartupLayoutSnapshot {
        let candidates: [CapturedMenuBarItem]
        let dividerFrame: CGRect
        let controlFrame: CGRect
        let signature: String
    }

    private struct ResidentPinPlan {
        let victims: [CapturedMenuBarItem]
        let possible: Bool
    }

    private enum MenuExtraIndexingZone: Equatable {
        case visible
        case collected
        case hidden
        case fixed
    }

    private struct MenuExtraIndexingSnapshot {
        let itemsByID: [CGWindowID: CapturedMenuBarItem]
        let zonesByID: [CGWindowID: MenuExtraIndexingZone]
        let collectedOrder: [CGWindowID]
        let hiddenOrder: [CGWindowID]
        let visibleOrder: [CGWindowID]
        let fixedOrder: [CGWindowID]
    }

    private enum MenuExtraIndexingResult {
        case notNeeded
        case restored(Set<CGWindowID>)
        case failed
    }

    let store: MenuBarStore = {
        PABarApplicationIdentity.migrateLegacyUserDefaultsIfNeeded()
        return MenuBarStore()
    }()
    let updateChecker = UpdateChecker()

    // NSApplicationDelegateAdaptor is installed after SwiftUI has started
    // building the app, so claim the process-wide lock while the delegate is
    // being constructed rather than waiting for a launch notification.
    private var singleInstanceLockFileDescriptor = AppDelegate.claimSingleInstanceLock()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var detachedPanel: NSPanel?
    private var settingsWindowController: NSWindowController?
    private var screenCapturePermissionWindowController: NSWindowController?
    private var accessibilityPermissionWindowController: NSWindowController?
    private var settingsSceneIsVisible = false
    private var applicationStarted = false
    private var quickSearchPanel: NSPanel?
    private var quickSearchKeyMonitor: Any?
    private let quickSearchSession = MenuBarSearchSession()
    private var userRevealCaptureTask: Task<Void, Never>?
    private var hoverSamplingTask: Task<Void, Never>?
    private var hoverDwellStart: TimeInterval?
    private var hoverEventDwellTask: Task<Void, Never>?
    private var hoverEventDwellGeneration = 0
    private var hoverEventIsInside = false
    private var hoverEventEntryStart: TimeInterval?
    private var hoverEventExitGraceTask: Task<Void, Never>?
    private var hoverEventExitGraceGeneration = 0
    private var hoverRequiresPointerExit = false
    private var hoverWindowID: CGWindowID?
    private var hoverWindowFrame: CGRect?
    private var hoverWindowFrameUpdatedAt: TimeInterval?
    private var hoverTrackingRegistrations: [(view: NSView, area: NSTrackingArea)] = []
    private var hoverTrackingOwner: HoverTrackingOwner?
    private var hoverMaskMouseMonitor: Any?
    private var hoverMaskMouseLocalMonitor: Any?
    private var hoverMaskFrame: CGRect?
    private var hoverMaskFrameUpdatedAt: TimeInterval?
    private var hoverPreferenceCancellable: AnyCancellable?
    private var revealSessionTask: Task<Void, Never>?
    private var revealSessionGeneration = 0
    private var glyphOverlayRefreshTask: Task<Void, Never>?
    private var managerControlClickMonitor: Any?
    private var managerControlClickLocalMonitor: Any?
    private var managerControlClickHandledAt: TimeInterval?
    private var hotKeyRef: EventHotKeyRef?
    private var quickSearchHotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var systemItemActivationTask: Task<Void, Never>?
    private var systemItemOperationTask: Task<Void, Never>?
    private var activeSystemItemOperationCount = 0
    private var initialSystemSetupTask: Task<Void, Never>?
    private var runtimeMenuItemRefreshTask: Task<Void, Never>?
    private var didAttemptAutomaticMenuExtraIndexing = false
    private let menuBarHider = MenuBarHider()
    private let captureService = MenuBarCaptureService()
    private let proxyManager = MenuBarProxyManager()
    private let menuWindowRelocator = MenuWindowRelocator()
    private lazy var glyphOverlayController = MenuBarGlyphOverlayController(
        activate: { [weak self] id in
            self?.activateSystemItem(id, fromGlyphOverlay: true)
        }
    )

    private static let quickSearchNumberKeyMap: [UInt16: Int] = [
        18: 0, // 1
        19: 1, // 2
        20: 2, // 3
        21: 3, // 4
        23: 4, // 5
        22: 5, // 6
        26: 6, // 7
        28: 7, // 8
        25: 8  // 9
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        let existingApplication = existingApplicationInstance()
        guard singleInstanceLockFileDescriptor >= 0, existingApplication == nil else {
            terminateDuplicateInstance(activating: existingApplication)
            return
        }
        NSApp.setActivationPolicy(.accessory)
        store.isExpanded = false
        store.searchText = ""

        startApplication()
    }

    private func startApplication() {
        guard !applicationStarted else { return }
        applicationStarted = true
        updateChecker.start()

        let savedIdentityOrder = proxyManager.restorableSavedIdentityOrder
        // Resolve the real application-owned menu-extra names while the
        // native bar is still in its natural layout. This also covers a
        // first launch with no saved pin order; after the divider reflows,
        // system-wide hit testing can report a hosted placeholder identity.
        captureService.preparePreDividerMenuExtraCandidates()
        if !savedIdentityOrder.isEmpty {
            // Preserve the AX-derived identities while every native item is
            // naturally visible. AppKit can temporarily drop those fields
            // when the divider/control are inserted and the bar reflows.
            captureService.cacheVisibleStableIdentities()
        }

        // Capture the naturally visible native bar before PABar inserts its
        // divider/control. Later discovery can preserve these images by their
        // durable identity after the one-way startup collapse.
        seedVisibleSystemImages()
        menuBarHider.installDivider()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menuBarHider.configureControlItem(statusItem)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: "PABar")
            button.image?.isTemplate = true
            button.toolTip = "PABar · ⌃⌘B"
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        installHoverPreferenceObservation()

        // Native menu-bar moves synthesize pointer events outside this
        // window. Keep dismissal under our own click monitor so those events
        // do not close the manager while a card toggle is running.
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 388, height: 590)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPanel(
                store: store,
                openSettings: openSettings,
                toggleCollection: toggleSystemCollection,
                refreshSystemItems: refreshSystemItems,
                pinSystemItem: pinSystemItem,
                collectSystemItem: collectSystemItem,
                moveSystemItemToLayout: moveSystemItemToLayout,
                reorderSystemItem: reorderSystemItemFromPanel,
                activateSystemItem: { [weak self] id in
                    self?.activateSystemItem(id)
                }
            )
        )

        installManagerControlClickMonitor()
        installSystemHotKey()
        installRuntimeMenuItemObservation()

        store.screenCapturePermissionGranted = CGPreflightScreenCaptureAccess()
        store.accessibilityPermissionGranted = AXIsProcessTrusted()
        if !store.screenCapturePermissionGranted {
            showScreenCapturePermissionGuide()
        } else if !store.accessibilityPermissionGranted {
            showAccessibilityPermissionGuide()
        }

        // Sample durable AX identities while every native status item is
        // still visible. The cache is session-only and is consumed after the
        // first collapse, avoiding a reveal flash on ordinary launch.
        if savedIdentityOrder.isEmpty || !store.accessibilityPermissionGranted {
            captureService.cacheVisibleStableIdentities()
            seedVisibleSystemImages()
            setSystemCollection(collapsed: true)
            scheduleInitialCapture()
        } else {
            // Restore saved native items while the divider is still revealed.
            // This keeps the first collapse one-way instead of collapsing and
            // then revealing again to rediscover an identity.
            initialSystemSetupTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.completeInitialSystemSetup(savedIdentityOrder: savedIdentityOrder)
                self.initialSystemSetupTask = nil
                self.reconcileEventHoverIfPointerIsInside()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        defer { releaseSingleInstanceLock() }
        updateChecker.stop()
        guard applicationStarted else { return }
        closeQuickSearch()
        userRevealCaptureTask?.cancel()
        userRevealCaptureTask = nil
        cancelHoverSampling()
        cancelHoverEventDwell()
        cancelHoverEventExitGrace()
        removeHoverTrackingArea()
        removeHoverMaskMouseMonitor()
        hoverRequiresPointerExit = false
        hoverPreferenceCancellable?.cancel()
        hoverPreferenceCancellable = nil
        revealSessionTask?.cancel()
        revealSessionTask = nil
        revealSessionGeneration &+= 1
        stopGlyphOverlayUpdates()
        if let managerControlClickMonitor {
            NSEvent.removeMonitor(managerControlClickMonitor)
            self.managerControlClickMonitor = nil
        }
        if let managerControlClickLocalMonitor {
            NSEvent.removeMonitor(managerControlClickLocalMonitor)
            self.managerControlClickLocalMonitor = nil
        }
        systemItemActivationTask?.cancel()
        systemItemOperationTask?.cancel()
        initialSystemSetupTask?.cancel()
        runtimeMenuItemRefreshTask?.cancel()
        runtimeMenuItemRefreshTask = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        snapshotCurrentPinnedOrder()
        menuBarHider.restoreAndRemove()
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let quickSearchHotKeyRef { UnregisterEventHotKey(quickSearchHotKeyRef) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
    }

    private var applicationBundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? PABarApplicationIdentity.bundleIdentifier
    }

    private func existingApplicationInstance() -> NSRunningApplication? {
        let bundleIdentifiers = [applicationBundleIdentifier]
            + PABarApplicationIdentity.legacyBundleIdentifiers
        return bundleIdentifiers.lazy.compactMap { bundleIdentifier in
            NSRunningApplication.runningApplications(
                withBundleIdentifier: bundleIdentifier
            ).first { application in
                application.processIdentifier != getpid() && !application.isTerminated
            }
        }.first
    }

    private static func claimSingleInstanceLock() -> Int32 {
        let bundleIdentifier = Bundle.main.bundleIdentifier
            ?? PABarApplicationIdentity.bundleIdentifier
        let lockFileName = "\(bundleIdentifier).\(getuid()).instance.lock"
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(lockFileName, isDirectory: false)
        let descriptor = Darwin.open(
            lockURL.path,
            O_CREAT | O_RDWR,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { return -1 }

        guard Darwin.lockf(descriptor, F_TLOCK, 0) == 0 else {
            Darwin.close(descriptor)
            return -1
        }

        return descriptor
    }

    private func releaseSingleInstanceLock() {
        guard singleInstanceLockFileDescriptor >= 0 else { return }
        _ = Darwin.lockf(singleInstanceLockFileDescriptor, F_ULOCK, 0)
        Darwin.close(singleInstanceLockFileDescriptor)
        singleInstanceLockFileDescriptor = -1
    }

    private func terminateDuplicateInstance(
        activating existingApplication: NSRunningApplication?
    ) {
        NSApp.setActivationPolicy(.prohibited)
        if let existingApplication {
            existingApplication.activate(options: [.activateAllWindows])
        }

        // A simultaneous primary launch may own the lock a fraction before
        // it appears in NSRunningApplication. Retry once, then terminate this
        // duplicate without installing any menu-bar state.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            if let primary = self?.existingApplicationInstance() {
                primary.activate(options: [.activateAllWindows])
            }
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard applicationStarted else { return true }
        if !CGPreflightScreenCaptureAccess() {
            showScreenCapturePermissionGuide()
            return true
        }
        if !AXIsProcessTrusted() {
            showAccessibilityPermissionGuide()
            return true
        }
        if let settingsWindow = settingsWindowController?.window, settingsWindow.isVisible {
            setSettingsApplicationVisibility(true)
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow.makeKeyAndOrderFront(nil)
        } else if settingsSceneIsVisible {
            setSettingsApplicationVisibility(true)
            NSApp.activate(ignoringOtherApps: true)
            NSApp.keyWindow?.makeKeyAndOrderFront(nil)
        } else {
            showDetachedPanel()
        }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard applicationStarted else { return }

        if screenCapturePermissionWindowController?.window?.isVisible == true,
           CGPreflightScreenCaptureAccess() {
            finishScreenCaptureAuthorization()
        }
        if accessibilityPermissionWindowController?.window?.isVisible == true,
           AXIsProcessTrusted() {
            finishAccessibilityAuthorization()
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        guard applicationStarted else { return }
        closeQuickSearch()

        // Moving a native menu-extra can temporarily deactivate PABar even
        // though the user clicked inside the manager. The outside-click
        // monitor remains responsible for genuine user dismissal.
        guard activeSystemItemOperationCount == 0,
              !store.isCapturingSystemItems
        else { return }
        closeManagementPanel()
    }

    @objc private func statusItemClicked() {
        closeQuickSearch()
        resetHoverDwell()
        cancelHoverEventDwell()
        cancelHoverEventExitGrace()
        hoverEventIsInside = true
        if hoverEventEntryStart == nil {
            hoverEventEntryStart = ProcessInfo.processInfo.systemUptime
        }
        hoverRequiresPointerExit = true
        if NSApp.currentEvent?.type == .leftMouseUp,
           let handledAt = managerControlClickHandledAt {
            let elapsed = ProcessInfo.processInfo.systemUptime - handledAt
            managerControlClickHandledAt = nil
            if elapsed >= 0, elapsed <= 0.5 {
                return
            }
        }

        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else if NSApp.currentEvent?.modifierFlags.contains(.option) == true ||
                    store.clickStatusItemShowsManager {
            togglePopover()
        } else {
            toggleNativeReveal()
        }
    }

    private func installHoverPreferenceObservation() {
        hoverPreferenceCancellable = Publishers.CombineLatest4(
            store.$expandOnHover,
            store.$hoverDetectionMethod,
            store.$hoverOnStatusItem,
            store.$hoverOnMenuBarMask
        )
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled, method, hoverOnStatusItem, hoverOnMenuBarMask in
                self?.updateHoverDetection(
                    enabled: enabled,
                    method: method,
                    hoverOnStatusItem: hoverOnStatusItem,
                    hoverOnMenuBarMask: hoverOnMenuBarMask
                )
            }
        updateHoverDetection(
            enabled: store.expandOnHover,
            method: store.hoverDetectionMethod,
            hoverOnStatusItem: store.hoverOnStatusItem,
            hoverOnMenuBarMask: store.hoverOnMenuBarMask
        )
    }

    private func updateHoverDetection(
        enabled: Bool,
        method: HoverDetectionMethod,
        hoverOnStatusItem: Bool,
        hoverOnMenuBarMask: Bool
    ) {
        cancelHoverSampling()
        cancelHoverEventDwell()
        removeHoverTrackingArea()
        removeHoverMaskMouseMonitor()

        guard enabled, hoverOnStatusItem || hoverOnMenuBarMask else { return }

        switch method {
        case .eventDriven:
            installHoverTrackingAreas(
                hoverOnStatusItem: hoverOnStatusItem,
                hoverOnMenuBarMask: hoverOnMenuBarMask
            )
        case .polling:
            startHoverSampling()
        }
    }

    private func startHoverSampling() {
        guard hoverSamplingTask == nil else { return }
        hoverSamplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.sampleHoverPointer()
                do {
                    try await Task.sleep(for: .seconds(store.hoverSamplingInterval))
                } catch {
                    return
                }
            }
        }
    }

    private func installHoverTrackingAreas(
        hoverOnStatusItem: Bool,
        hoverOnMenuBarMask: Bool
    ) {
        if hoverOnMenuBarMask {
            installHoverMaskMouseMonitor()
        }

        var trackingViews: [NSView] = []
        if hoverOnStatusItem, let button = statusItem?.button {
            trackingViews.append(button)
        }
        guard hoverTrackingRegistrations.isEmpty, !trackingViews.isEmpty else {
            reconcileEventHoverIfPointerIsInside()
            return
        }

        let owner = HoverTrackingOwner()
        owner.onMouseEntered = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleHoverMouseEntered()
            }
        }
        owner.onMouseExited = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleHoverMouseExited()
            }
        }
        owner.onMouseMoved = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleHoverMouseMoved()
            }
        }

        for trackingView in trackingViews {
            let trackingArea = NSTrackingArea(
                rect: trackingView.bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: owner,
                userInfo: nil
            )
            trackingView.window?.acceptsMouseMovedEvents = true
            trackingView.addTrackingArea(trackingArea)
            hoverTrackingRegistrations.append((trackingView, trackingArea))
        }
        hoverTrackingOwner = owner
        reconcileEventHoverIfPointerIsInside()
    }

    private func removeHoverTrackingArea() {
        for registration in hoverTrackingRegistrations {
            registration.view.removeTrackingArea(registration.area)
        }
        hoverTrackingRegistrations.removeAll()
        hoverTrackingOwner?.onMouseEntered = nil
        hoverTrackingOwner?.onMouseExited = nil
        hoverTrackingOwner?.onMouseMoved = nil
        hoverTrackingOwner = nil
        hoverEventIsInside = false
        hoverEventEntryStart = nil
        cancelHoverEventExitGrace()
    }

    private func installHoverMaskMouseMonitor() {
        guard hoverMaskMouseMonitor == nil,
              hoverMaskMouseLocalMonitor == nil else { return }

        hoverMaskMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleHoverTargetPositionChanged()
            }
        }
        hoverMaskMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved]
        ) { [weak self] event in
            self?.handleHoverTargetPositionChanged()
            return event
        }
        clearHoverMaskFrameCache()
    }

    private func removeHoverMaskMouseMonitor() {
        if let hoverMaskMouseMonitor {
            NSEvent.removeMonitor(hoverMaskMouseMonitor)
            self.hoverMaskMouseMonitor = nil
        }
        if let hoverMaskMouseLocalMonitor {
            NSEvent.removeMonitor(hoverMaskMouseLocalMonitor)
            self.hoverMaskMouseLocalMonitor = nil
        }
        clearHoverMaskFrameCache()
    }

    private func cancelHoverSampling() {
        hoverSamplingTask?.cancel()
        hoverSamplingTask = nil
        resetHoverDwell()
        clearHoverWindowCache()
    }

    private func cancelHoverEventDwell() {
        hoverEventDwellGeneration &+= 1
        hoverEventDwellTask?.cancel()
        hoverEventDwellTask = nil
    }

    private func finishHoverEventDwell(generation: Int) {
        guard hoverEventDwellGeneration == generation else { return }
        hoverEventDwellTask = nil
    }

    private func cancelHoverEventExitGrace() {
        hoverEventExitGraceGeneration &+= 1
        hoverEventExitGraceTask?.cancel()
        hoverEventExitGraceTask = nil
    }

    private func scheduleHoverEventExitGrace() {
        cancelHoverEventExitGrace()
        let generation = hoverEventExitGraceGeneration
        hoverEventExitGraceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                guard self.hoverEventExitGraceGeneration == generation else { return }
                self.hoverEventExitGraceTask = nil
                return
            }
            guard self.hoverEventExitGraceGeneration == generation else { return }
            self.hoverEventExitGraceTask = nil
            guard !self.hoverEventIsInside else { return }

            self.cancelHoverEventDwell()
            self.hoverEventEntryStart = nil
            self.hoverRequiresPointerExit = false
        }
    }

    private func scheduleHoverEventDwell(after delay: TimeInterval) {
        guard hoverEventDwellTask == nil else { return }
        let generation = hoverEventDwellGeneration
        hoverEventDwellTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, delay)))
            } catch {
                self.finishHoverEventDwell(generation: generation)
                return
            }

            guard self.hoverEventDwellGeneration == generation else { return }
            self.hoverEventDwellTask = nil
            guard self.hoverEventIsInside else { return }
            self.revealFromHoverIfEligible()
        }
    }

    private func handleHoverPointerInside() {
        cancelHoverEventExitGrace()
        hoverEventIsInside = true
        guard store.expandOnHover,
              store.hoverDetectionMethod == .eventDriven else { return }

        if hoverEventEntryStart == nil {
            hoverEventEntryStart = ProcessInfo.processInfo.systemUptime
        }
        guard !hoverRequiresPointerExit,
              let entryStart = hoverEventEntryStart else { return }

        let elapsed = ProcessInfo.processInfo.systemUptime - entryStart
        let remaining = store.hoverRevealDelay - elapsed
        if remaining <= 0 {
            revealFromHoverIfEligible()
        } else {
            scheduleHoverEventDwell(after: remaining)
        }
    }

    private func reconcileEventHoverIfPointerIsInside() {
        guard store.expandOnHover,
              store.hoverDetectionMethod == .eventDriven,
              isPointerInsideHoverTarget() else { return }
        handleHoverPointerInside()
    }

    private func handleHoverMouseEntered() {
        handleHoverTargetPositionChanged()
    }

    private func handleHoverMouseMoved() {
        handleHoverTargetPositionChanged()
    }

    private func handleHoverMouseExited() {
        handleHoverTargetPositionChanged()
    }

    private func handleHoverTargetPositionChanged() {
        guard store.expandOnHover,
              store.hoverDetectionMethod == .eventDriven else { return }

        if isPointerInsideHoverTarget() {
            handleHoverPointerInside()
        } else if hoverEventIsInside {
            markHoverPointerOutside()
        }
    }

    private func markHoverPointerOutside() {
        hoverEventIsInside = false
        scheduleHoverEventExitGrace()
    }

    private func resetHoverDwell() {
        hoverDwellStart = nil
    }

    private func isPointerInsideHoverTarget() -> Bool {
        guard let point = CGEvent(source: nil)?.location else { return false }
        let controlFrame = currentHoverWindowFrame()
        if store.hoverOnStatusItem,
           let statusFrame = controlFrame,
           statusFrame.insetBy(dx: -3, dy: -3).contains(point) {
            return true
        }
        if store.hoverOnMenuBarMask {
            if let controlFrame {
                let menuBarBand = controlFrame.insetBy(dx: 0, dy: -6)
                guard point.y >= menuBarBand.minY,
                      point.y <= menuBarBand.maxY else { return false }
            }
            if let maskFrame = currentHoverMaskFrame(),
               maskFrame.insetBy(dx: -3, dy: -3).contains(point) {
                return true
            }
        }
        return false
    }

    private func currentHoverMaskFrame() -> CGRect? {
        let now = ProcessInfo.processInfo.systemUptime
        if let hoverMaskFrame,
           let updatedAt = hoverMaskFrameUpdatedAt,
           now - updatedAt < 0.25 {
            return hoverMaskFrame
        }

        let frame = menuBarHider.hoverMaskFrame
        hoverMaskFrame = frame
        hoverMaskFrameUpdatedAt = now
        return frame
    }

    private func clearHoverMaskFrameCache() {
        hoverMaskFrame = nil
        hoverMaskFrameUpdatedAt = nil
    }

    private func currentHoverWindowFrame() -> CGRect? {
        let now = ProcessInfo.processInfo.systemUptime
        if let hoverWindowFrame,
           let updatedAt = hoverWindowFrameUpdatedAt,
           now - updatedAt < 1 {
            return hoverWindowFrame
        }

        if let hoverWindowID,
           let windowFrame = singleWindowFrame(for: hoverWindowID) {
            self.hoverWindowFrame = windowFrame
            hoverWindowFrameUpdatedAt = now
            return windowFrame
        }

        clearHoverWindowCache()
        if let rawWindowNumber = statusItem?.button?.window?.windowNumber,
           let windowID = CGWindowID(exactly: rawWindowNumber),
           windowID > 0,
           let windowFrame = singleWindowFrame(for: windowID) {
            hoverWindowID = windowID
            hoverWindowFrame = windowFrame
            hoverWindowFrameUpdatedAt = now
            return windowFrame
        }

        guard let candidate = discoverHoverWindow() else { return nil }

        hoverWindowID = candidate.id
        hoverWindowFrame = candidate.frame
        hoverWindowFrameUpdatedAt = now
        return candidate.frame
    }

    private func discoverHoverWindow() -> HoverWindowCandidate? {
        guard let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        let candidates = windows.compactMap { info -> HoverWindowCandidate? in
            guard
                (info[kCGWindowName as String] as? String) == "PABar.Control",
                let rawWindowID = info[kCGWindowNumber as String] as? NSNumber,
                let windowID = CGWindowID(exactly: rawWindowID.int64Value),
                windowID > 0,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                let windowFrame = CGRect(dictionaryRepresentation: bounds),
                windowFrame.width > 0,
                windowFrame.height > 0
            else { return nil }

            return HoverWindowCandidate(
                id: windowID,
                frame: windowFrame,
                ownerPID: (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0,
                isOnScreen: (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            )
        }

        let ownedCandidates = candidates.filter { $0.ownerPID == getpid() }
        let preferredCandidates = ownedCandidates.isEmpty ? candidates : ownedCandidates
        return preferredCandidates.sorted { lhs, rhs in
            if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
            if lhs.hasNormalFrame != rhs.hasNormalFrame { return lhs.hasNormalFrame }
            return lhs.frame.minX > rhs.frame.minX
        }.first
    }

    private func singleWindowFrame(for windowID: CGWindowID) -> CGRect? {
        guard
            let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
            let windowInfo = windows.first,
            let windowName = windowInfo[kCGWindowName as String] as? String,
            windowName == "PABar.Control",
            let bounds = windowInfo[kCGWindowBounds as String] as? NSDictionary,
            let windowFrame = CGRect(dictionaryRepresentation: bounds),
            windowFrame.width > 0,
            windowFrame.height > 0
        else { return nil }
        return windowFrame
    }

    private func clearHoverWindowCache() {
        hoverWindowID = nil
        hoverWindowFrame = nil
        hoverWindowFrameUpdatedAt = nil
    }

    private func sampleHoverPointer() {
        guard store.expandOnHover, store.hoverDetectionMethod == .polling else {
            cancelHoverSampling()
            return
        }

        guard isPointerInsideHoverTarget() else {
            resetHoverDwell()
            hoverRequiresPointerExit = false
            return
        }

        guard !hoverRequiresPointerExit else {
            resetHoverDwell()
            return
        }

        if hoverDwellStart == nil {
            hoverDwellStart = ProcessInfo.processInfo.systemUptime
            return
        }

        guard let dwellStart = hoverDwellStart,
              ProcessInfo.processInfo.systemUptime - dwellStart >= store.hoverRevealDelay else { return }
        resetHoverDwell()

        revealFromHoverIfEligible()
    }

    private func revealFromHoverIfEligible() {
        let canReveal = store.expandOnHover &&
            menuBarHider.isCollapsed &&
            !popover.isShown &&
            detachedPanel?.isVisible != true &&
            settingsWindowController?.window?.isVisible != true &&
            initialSystemSetupTask == nil &&
            systemItemActivationTask == nil &&
            !store.isCapturingSystemItems &&
            activeSystemItemOperationCount == 0 &&
            revealSessionTask == nil
        guard canReveal else { return }

        hoverRequiresPointerExit = true
        beginNativeReveal(waitForMenuBarEntry: false)
    }

    private func installManagerControlClickMonitor() {
        guard managerControlClickMonitor == nil, managerControlClickLocalMonitor == nil else { return }
        managerControlClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleManagerPanelMouseDown(event)
            }
        }
        managerControlClickLocalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            self?.handleManagerPanelMouseDown(event)
            return event
        }
    }

    private func handleManagerPanelMouseDown(_ event: NSEvent) {
        guard popover.isShown || detachedPanel?.isVisible == true else { return }

        // Ignore the synthetic mouse sequence used to move a native menu-bar
        // item. The original card click has already been accepted, and this
        // follow-up sequence must not be mistaken for an outside click.
        guard activeSystemItemOperationCount == 0,
              !store.isCapturingSystemItems
        else { return }

        // NSWindow.frame is in AppKit's bottom-left screen coordinates. Keep
        // it separate from the Quartz point used by menu-bar geometry below.
        let panelPoint = NSEvent.mouseLocation
        let managerWindows = [
            popover.contentViewController?.view.window,
            detachedPanel
        ].compactMap { $0 }
        let isInsideManagerWindow = managerWindows.contains {
            $0.isVisible && $0.frame.contains(panelPoint)
        }
        let quartzPoint = event.cgEvent?.location ?? CGEvent(source: nil)?.location
        let isInsideStatusControl = quartzPoint.map { point in
            menuBarHider.controlFrame?
                .insetBy(dx: -6, dy: -6)
                .contains(point) == true
        } ?? false

        // Keep card/search/settings clicks in the manager alive. An outside
        // click closes both manager presentation paths before the other app
        // receives focus, while the status control remains available for its
        // native reveal/toggle action.
        if !isInsideManagerWindow && !isInsideStatusControl {
            closeManagementPanel()
        }

        handleManagerControlClickMonitor(event)
    }

    private func handleManagerControlClickMonitor(_ event: NSEvent) {
        guard popover.isShown || detachedPanel?.isVisible == true,
              !store.clickStatusItemShowsManager else { return }

        guard event.type == .leftMouseDown else { return }

        let disallowedModifiers: NSEvent.ModifierFlags = [.option, .command, .control, .shift]
        guard event.modifierFlags.intersection(disallowedModifiers).isEmpty,
              let point = event.cgEvent?.location ?? CGEvent(source: nil)?.location,
              let controlFrame = menuBarHider.controlFrame,
              controlFrame.insetBy(dx: -6, dy: -6).contains(point)
        else { return }

        managerControlClickHandledAt = ProcessInfo.processInfo.systemUptime
        beginNativeReveal()
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        closeQuickSearch()
        collapseNativeReveal()
        if popover.isShown || detachedPanel?.isVisible == true {
            popover.performClose(nil)
            detachedPanel?.orderOut(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            refreshIfCacheIsEmpty()
        }
    }

    private func showContextMenu() {
        collapseNativeReveal()
        let menu = NSMenu()
        let searchItem = menu.addItem(
            withTitle: "搜索菜单栏项目",
            action: #selector(openQuickSearchAction),
            keyEquivalent: ""
        )
        searchItem.target = self
        let openItem = menu.addItem(withTitle: "管理面板", action: #selector(togglePopover), keyEquivalent: "")
        openItem.target = self
        let settingsItem = menu.addItem(withTitle: "偏好设置", action: #selector(openSettingsAction), keyEquivalent: "")
        settingsItem.target = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func toggleNativeReveal() {
        toggleNativeReveal(waitForMenuBarEntry: nil)
    }

    private func toggleNativeReveal(waitForMenuBarEntry: Bool?) {
        if menuBarHider.isCollapsed {
            beginNativeReveal(waitForMenuBarEntry: waitForMenuBarEntry)
        } else {
            collapseNativeReveal()
        }
    }

    private func beginNativeReveal(waitForMenuBarEntry: Bool? = nil) {
        revealSessionTask?.cancel()
        revealSessionTask = nil
        revealSessionGeneration &+= 1
        let generation = revealSessionGeneration
        let initialPointer = CGEvent(source: nil)?.location
        let shouldWaitForMenuBarEntry = waitForMenuBarEntry ??
            !menuBarHider.isPointerInMenuBar(initialPointer)

        popover.performClose(nil)
        detachedPanel?.orderOut(nil)

        let trackingSession = menuWindowRelocator.beginTrackingSession()

        _ = menuBarHider.setHiddenItemsRevealed(false)
        guard menuBarHider.setCollapsed(false) else {
            store.systemItemsCollapsed = menuBarHider.isCollapsed
            store.lastError = "当前 macOS 版本不支持实验性菜单栏展开接口。"
            return
        }

        store.systemItemsCollapsed = false
        startGlyphOverlayUpdates()
        revealSessionTask = Task { [weak self] in
            guard let self else { return }
            await self.runNativeRevealSession(
                generation: generation,
                trackingSession: trackingSession,
                waitForMenuBarEntry: shouldWaitForMenuBarEntry
            )
            if self.revealSessionGeneration == generation {
                self.revealSessionTask = nil
            }
        }
    }

    private func collapseNativeReveal() {
        stopGlyphOverlayUpdates()
        guard !menuBarHider.isCollapsed || revealSessionTask != nil else { return }
        revealSessionGeneration &+= 1
        revealSessionTask?.cancel()
        revealSessionTask = nil
        _ = menuBarHider.setHiddenItemsRevealed(false)
        let succeeded = menuBarHider.setCollapsed(true)
        store.systemItemsCollapsed = menuBarHider.isCollapsed
        if !succeeded {
            store.lastError = "当前 macOS 版本不支持实验性菜单栏收纳接口。"
        }
    }

    private func runNativeRevealSession(
        generation: Int,
        trackingSession: MenuWindowRelocator.TrackingSession,
        waitForMenuBarEntry: Bool
    ) async {
        var waitingForMenuBarEntry = waitForMenuBarEntry
        var entryGraceSamples = 0
        var outsideMenuBarSince: TimeInterval?

        while !Task.isCancelled, generation == revealSessionGeneration {
            let pointer = CGEvent(source: nil)?.location
            let pointerInMenuBar = menuBarHider.isPointerInMenuBar(pointer)
            let popupIsActive = menuWindowRelocator.hasRelevantPopup(
                in: trackingSession,
                near: pointer
            )

            if !store.collapseOnPointerExit {
                waitingForMenuBarEntry = false
                entryGraceSamples = 0
                outsideMenuBarSince = nil
            } else if waitingForMenuBarEntry {
                if pointerInMenuBar || popupIsActive {
                    waitingForMenuBarEntry = false
                    outsideMenuBarSince = nil
                } else {
                    entryGraceSamples += 1
                    if entryGraceSamples >= 10 {
                        collapseNativeReveal()
                        return
                    }
                }
            } else if pointerInMenuBar || popupIsActive {
                outsideMenuBarSince = nil
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                if outsideMenuBarSince == nil {
                    outsideMenuBarSince = now
                }
                if let outsideMenuBarSince,
                   now - outsideMenuBarSince >= store.hoverCollapseDelay {
                    collapseNativeReveal()
                    return
                }
            }

            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func installSystemHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == 0x50414252 else {
                return OSStatus(eventNotHandledErr)
            }
            let appDelegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            let pressedID = hotKeyID.id
            Task { @MainActor in
                guard appDelegate.store.shortcutEnabled else { return }
                switch pressedID {
                case 1:
                    appDelegate.toggleSystemCollection()
                case 2:
                    appDelegate.showQuickSearch()
                default:
                    break
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &hotKeyHandler
        )

        let hotKeyID = EventHotKeyID(signature: 0x50414252, id: 1)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_B),
            UInt32(controlKey | cmdKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        let quickSearchHotKeyID = EventHotKeyID(signature: 0x50414252, id: 2)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_B),
            UInt32(optionKey | cmdKey),
            quickSearchHotKeyID,
            GetApplicationEventTarget(),
            0,
            &quickSearchHotKeyRef
        )
    }

    private func toggleDetachedPanel() {
        if detachedPanel?.isVisible == true {
            detachedPanel?.orderOut(nil)
        } else {
            showDetachedPanel()
        }
    }

    private func showDetachedPanel() {
        closeQuickSearch()
        collapseNativeReveal()
        popover.performClose(nil)

        let panel: NSPanel
        if let detachedPanel {
            panel = detachedPanel
        } else {
            panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 388, height: 590),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            panel.contentViewController = NSHostingController(
                rootView: MenuBarPanel(
                    store: store,
                    openSettings: openSettings,
                    toggleCollection: toggleSystemCollection,
                    refreshSystemItems: refreshSystemItems,
                    pinSystemItem: pinSystemItem,
                    collectSystemItem: collectSystemItem,
                    moveSystemItemToLayout: moveSystemItemToLayout,
                    reorderSystemItem: reorderSystemItemFromPanel,
                    activateSystemItem: { [weak self] id in
                        self?.activateSystemItem(id)
                    }
                )
            )
            detachedPanel = panel
        }

        panel.setContentSize(NSSize(width: 388, height: 590))
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        // Read the realized frame after ordering the panel in. This avoids a
        // zero-width pre-order frame placing the detached panel off-screen on
        // some Retina displays.
        let screen = NSScreen.main ?? NSScreen.screens.first
        if let visibleFrame = screen?.visibleFrame {
            let width = max(panel.frame.width, 388)
            let height = max(panel.frame.height, 590)
            let origin = NSPoint(
                x: max(visibleFrame.minX + 12, visibleFrame.maxX - width - 12),
                y: max(visibleFrame.minY + 10, visibleFrame.maxY - height - 10)
            )
            panel.setFrameOrigin(origin)
        }
        refreshIfCacheIsEmpty()
    }

    private func closeManagementPanel() {
        if popover.isShown {
            popover.performClose(nil)
        }
        detachedPanel?.orderOut(nil)
    }

    private func toggleSystemCollection() {
        hoverRequiresPointerExit = true
        if !menuBarHider.isCollapsed {
            collapseNativeReveal()
            return
        }
        setSystemCollection(collapsed: !menuBarHider.isCollapsed)
        scheduleUserRevealCapture()
    }

    private func scheduleUserRevealCapture() {
        userRevealCaptureTask?.cancel()
        userRevealCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.userRevealCaptureTask = nil }

            do {
                // Let the genuine user reveal finish its native reflow before
                // associating hosted Item-0 windows with their glyphs.
                try await Task.sleep(for: .milliseconds(600))
            } catch {
                return
            }

            guard
                !Task.isCancelled,
                !self.menuBarHider.isCollapsed,
                !self.store.isCapturingSystemItems
            else { return }

            await self.captureService.refreshMenuExtraDisplayNames()
            guard !Task.isCancelled, !self.menuBarHider.isCollapsed else { return }
            self.captureService.cacheVisibleStableIdentities()
            self.seedVisibleSystemImages()
        }
    }

    private func setSystemCollection(collapsed: Bool) {
        // Ordinary reveal never opens the permanent-hidden layer. Repeat this
        // assertion for both directions so a cancelled indexing/repair task
        // cannot leak hidden items into a later shortcut or hover reveal.
        _ = menuBarHider.setHiddenItemsRevealed(false)
        let succeeded = menuBarHider.setCollapsed(collapsed)
        store.privateAPIAvailable = succeeded || !collapsed
        store.systemItemsCollapsed = menuBarHider.isCollapsed
        if menuBarHider.isCollapsed {
            stopGlyphOverlayUpdates()
        } else if succeeded {
            startGlyphOverlayUpdates()
        }
        if collapsed && !succeeded {
            store.lastError = "当前 macOS 版本不支持实验性菜单栏收纳接口。"
        }
    }

    private func startGlyphOverlayUpdates() {
        glyphOverlayRefreshTask?.cancel()
        glyphOverlayController.showCached(
            items: store.capturedSystemItems,
            controlFrame: menuBarHider.controlFrame,
            useLeftNotchSpace: store.useLeftNotchSpace
        )
        glyphOverlayRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Let AppKit publish the divider-length change, then follow the
            // first native reflow at display cadence. A fixed delay made the
            // overlay visibly arrive after the genuine status items.
            await Task.yield()
            var rapidPass = 0
            while !Task.isCancelled, !self.menuBarHider.isCollapsed {
                self.glyphOverlayController.update(
                    items: self.store.capturedSystemItems,
                    controlFrame: self.menuBarHider.controlFrame,
                    useLeftNotchSpace: self.store.useLeftNotchSpace,
                    rememberPlacement: rapidPass >= 8
                )
                rapidPass += 1
                try? await Task.sleep(
                    for: rapidPass < 12 ? .milliseconds(8) : .milliseconds(160)
                )
            }
            self.glyphOverlayController.hide()
            if !Task.isCancelled {
                self.glyphOverlayRefreshTask = nil
            }
        }
    }

    private func stopGlyphOverlayUpdates() {
        glyphOverlayRefreshTask?.cancel()
        glyphOverlayRefreshTask = nil
        glyphOverlayController.hide()
    }

    func refreshSystemItems() async {
        await refreshSystemItems(
            allowRevealFallback: true,
            allowsAutomaticIndexing: false,
            reconcilesLayoutIntents: false
        )
    }

    private func refreshSystemItems(
        allowRevealFallback: Bool,
        forceAutomaticIndexing: Bool = false,
        allowsAutomaticIndexing: Bool = false,
        reconcilesLayoutIntents: Bool = false
    ) async {
        guard !store.isCapturingSystemItems else { return }
        store.isCapturingSystemItems = true
        let previousOperation = systemItemOperationTask
        let refreshTask = Task { @MainActor [weak self] in
            await previousOperation?.value
            await self?.performSystemItemsRefresh(
                allowRevealFallback: allowRevealFallback,
                forceAutomaticIndexing: forceAutomaticIndexing,
                allowsAutomaticIndexing: allowsAutomaticIndexing,
                reconcilesLayoutIntents: reconcilesLayoutIntents
            )
        }
        systemItemOperationTask = refreshTask
        await refreshTask.value
        store.isCapturingSystemItems = false
    }

    private func performSystemItemsRefresh(
        allowRevealFallback: Bool,
        forceAutomaticIndexing: Bool,
        allowsAutomaticIndexing: Bool,
        reconcilesLayoutIntents: Bool
    ) async {
        guard CGPreflightScreenCaptureAccess() else {
            store.screenCapturePermissionGranted = false
            if allowRevealFallback {
                showScreenCapturePermissionGuide()
            }
            return
        }

        store.screenCapturePermissionGranted = true
        guard menuBarHider.isCollapsed else { return }

        await captureService.refreshMenuExtraDisplayNames()
        guard let discoveredItems = await captureService.discoverStableMenuBarItems() else {
            store.lastError = "菜单栏仍在同步多显示器项目，请稍后再刷新。"
            return
        }
        guard !discoveredItems.isEmpty else {
            store.replaceCapturedSystemItems([])
            return
        }

        do {
            let previousImages = preservingImages(for: discoveredItems)
            let capturedItems = try await captureService.captureImages(
                for: discoveredItems,
                preservingImages: previousImages
            )
            store.replaceCapturedSystemItems(capturedItems.map { item in
                var updated = item
                updated.isCollected = isActuallyCollected(item)
                return updated
            })

            let accessibilityGranted = AXIsProcessTrusted()
            store.accessibilityPermissionGranted = accessibilityGranted
            guard accessibilityGranted else {
                // Icon capture is still useful without Accessibility, but
                // indexing and saved-pin reconciliation can move native menu
                // extras. Defer those operations until the user has granted
                // permission instead of triggering a late system prompt.
                if allowRevealFallback {
                    showAccessibilityPermissionGuide()
                }
                reconcileDisplayedSystemItemStates()
                return
            }

            if reconcilesLayoutIntents {
                // Repair a native reflow before considering a full indexing pass.
                // A newly launched status item can push an older collected item to
                // the resident side even though the user never changed its intent.
                await reconcileCollectedLayoutIntents()
            }

            let shouldAttemptIndexing =
                allowsAutomaticIndexing && (
                    forceAutomaticIndexing ||
                    !didAttemptAutomaticMenuExtraIndexing ||
                    allowRevealFallback
                )
            if shouldAttemptIndexing {
                didAttemptAutomaticMenuExtraIndexing = true
                switch await indexUnresolvedMenuExtrasIfNeeded(
                    from: store.capturedSystemItems
                ) {
                case .notNeeded:
                    break
                case let .restored(indexedIDs):
                    refreshCapturedMetadataPreservingImages(
                        authorizingIdentityTransitionsFor: indexedIDs
                    )
                case .failed:
                    reconcileDisplayedSystemItemStates()
                    return
                }
            }

            if reconcilesLayoutIntents {
                await reconcileCollectedLayoutIntents()
                await reconcileSavedPinIntents(allowRevealFallback: allowRevealFallback)
            }
            reconcileDisplayedSystemItemStates()
        } catch {
            store.lastError = error.localizedDescription
        }
    }

    private func seedVisibleSystemImages() {
        let discoveredItems = captureService.discoverMenuBarItems()
        guard !discoveredItems.isEmpty else { return }

        let previousImages = preservingImages(for: discoveredItems)
        let capturedItems = captureService.captureVisibleImages(
            for: discoveredItems,
            preservingImages: previousImages
        )
        store.replaceCapturedSystemItems(capturedItems.map { item in
            var updated = item
            updated.isCollected = isActuallyCollected(item)
            return updated
        })
    }

    private func preservingImages(
        for discoveredItems: [CapturedMenuBarItem],
        authorizingIdentityTransitionsFor authorizedIDs: Set<CGWindowID> = []
    ) -> [String: NSImage] {
        let previousItemsByID = Dictionary(
            uniqueKeysWithValues: store.capturedSystemItems.map { ($0.id, $0) }
        )
        return discoveredItems.reduce(into: [String: NSImage]()) { images, item in
            guard let previous = previousItemsByID[item.id],
                  let image = previous.image,
                  previous.ownerBundleIdentifier == item.ownerBundleIdentifier,
                  previous.windowName == item.windowName,
                  previous.stableIdentity == item.stableIdentity ||
                    authorizedIDs.contains(item.id)
            else {
                return
            }
            if MenuBarLayoutRecord.isPersistableIdentity(previous.stableIdentity) ||
                authorizedIDs.contains(item.id) {
                images[previous.stableIdentity] = image
            }
            // A safe-slot learning pass may replace the durable identity while
            // the native WindowID remains the same. Preserve the real glyph
            // only for the exact transition that indexing just authorized.
            if MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) ||
                authorizedIDs.contains(item.id) {
                images[item.stableIdentity] = image
            }
        }
    }

    private func enqueueSystemItemOperation(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        let previousOperation = systemItemOperationTask
        activeSystemItemOperationCount += 1
        systemItemOperationTask = Task { @MainActor [weak self] in
            await previousOperation?.value
            guard let self else { return }
            defer { self.activeSystemItemOperationCount = max(0, self.activeSystemItemOperationCount - 1) }
            await operation()
        }
    }

    private func enqueueSystemItemOperationAndWait(
        _ operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let previousOperation = systemItemOperationTask
            activeSystemItemOperationCount += 1
            let operationTask = Task { @MainActor [weak self] in
                await previousOperation?.value
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }
                defer {
                    self.activeSystemItemOperationCount = max(
                        0,
                        self.activeSystemItemOperationCount - 1
                    )
                }
                continuation.resume(returning: await operation())
            }
            systemItemOperationTask = operationTask
        }
    }

    private func completeInitialSystemSetup(savedIdentityOrder: [String]) async {
        guard !Task.isCancelled else { return }
        guard ensureAccessibilityAuthorization() else {
            seedVisibleSystemImages()
            setSystemCollection(collapsed: true)
            scheduleInitialCapture()
            return
        }

        // AppKit may finish the native status-window reflow on the next main
        // run-loop turn after the divider/control are installed. The normal
        // launch path remains revealed during this short identity snapshot;
        // no delayed reveal is scheduled after the first collapse.
        try? await Task.sleep(for: .milliseconds(50))
        await captureService.refreshMenuExtraDisplayNames()
        guard let safelyPresentIdentities = captureService.cacheVisibleStableIdentities(
            expectedIdentities: Set(savedIdentityOrder)
        ) else {
            seedVisibleSystemImages()
            setSystemCollection(collapsed: true)
            store.lastError = "启动时无法安全确认已保存菜单栏项目的身份，已跳过自动移动。"
            scheduleInitialCapture()
            return
        }
        let activeSavedIdentityOrder = savedIdentityOrder.filter {
            safelyPresentIdentities.contains($0)
        }
        // The saved-order resolver intentionally replaces the session cache
        // with only identities authorized for startup movement. Augment that
        // cache with every other uniquely resolved item that is visible now,
        // so its native image can still be matched after the one-way collapse.
        captureService.cacheVisibleStableIdentities()
        seedVisibleSystemImages()
        setSystemCollection(collapsed: true)

        guard !activeSavedIdentityOrder.isEmpty else {
            scheduleInitialCapture()
            return
        }

        if let initialSnapshot = await waitForStableStartupLayout(
            savedIdentityOrder: activeSavedIdentityOrder
        ) {
            var snapshot = initialSnapshot
            var movedIdentities = Set<String>()

            while !Task.isCancelled {
                guard let plan = startupAppendPlan(
                    from: snapshot,
                    savedIdentityOrder: activeSavedIdentityOrder
                ), !plan.isEmpty else {
                    break
                }
                guard !plan.contains(where: movedIdentities.contains),
                      let identity = plan.first,
                      !movedIdentities.contains(identity)
                else {
                    break
                }

                setSystemCollection(collapsed: false)
                try? await Task.sleep(for: .milliseconds(75))
                let liveCandidates = captureService.discoverMenuBarItems()
                guard
                    let item = liveCandidates.first(where: {
                        $0.isMovable && $0.stableIdentity == identity
                    }),
                    let target = menuBarHider.pinDestination(for: item.originalFrame.width)
                else {
                    setSystemCollection(collapsed: true)
                    break
                }

                let moved = await moveSystemItemWhileRevealed(
                    item,
                    to: .visible,
                    point: target,
                    exactOrder: true,
                    forceMove: true
                )
                setSystemCollection(collapsed: true)
                guard moved else { break }
                movedIdentities.insert(identity)

                guard let progressedSnapshot = await waitForStableStartupLayout(
                    savedIdentityOrder: activeSavedIdentityOrder
                ), progressedSnapshot.signature != snapshot.signature,
                let movedItem = progressedSnapshot.candidates.first(where: {
                    $0.stableIdentity == identity
                }),
                isStartupResident(movedItem, in: progressedSnapshot) else {
                    break
                }
                snapshot = progressedSnapshot
            }
        }

        setSystemCollection(collapsed: true)
        if let finalSnapshot = await waitForStableStartupLayout(
            savedIdentityOrder: activeSavedIdentityOrder
        ) {
            if let remainingPlan = startupAppendPlan(
                from: finalSnapshot,
                savedIdentityOrder: activeSavedIdentityOrder
            ) {
                if !remainingPlan.isEmpty {
                    store.lastError = "启动时未能确认已在场常驻项目位于 PABar.Control 前的收纳区域。"
                }
            }
        }
        scheduleInitialCapture()
    }

    private func waitForStableStartupLayout(
        savedIdentityOrder: [String]
    ) async -> StartupLayoutSnapshot? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.75
        var previousSignature: String?
        var stableSince: TimeInterval?
        var latestSnapshot: StartupLayoutSnapshot?

        while !Task.isCancelled,
              ProcessInfo.processInfo.systemUptime < deadline {
            if let snapshot = startupLayoutSnapshot(savedIdentityOrder: savedIdentityOrder) {
                let now = ProcessInfo.processInfo.systemUptime
                if snapshot.signature == previousSignature {
                    latestSnapshot = snapshot
                    if hasSufficientStartupBand(
                        snapshot,
                        savedIdentityOrder: savedIdentityOrder
                    ) ||
                        now - (stableSince ?? now) >= 0.22 {
                        return snapshot
                    }
                } else {
                    previousSignature = snapshot.signature
                    stableSince = now
                    latestSnapshot = snapshot
                }
            } else {
                previousSignature = nil
                stableSince = nil
                latestSnapshot = nil
            }

            try? await Task.sleep(for: .milliseconds(40))
        }

        if let latestSnapshot,
           let stableSince,
           ProcessInfo.processInfo.systemUptime - stableSince >= 0.22 {
            return latestSnapshot
        }
        return nil
    }

    private func hasSufficientStartupBand(
        _ snapshot: StartupLayoutSnapshot,
        savedIdentityOrder: [String]
    ) -> Bool {
        let savedIdentities = Set(savedIdentityOrder)
        let savedItemsByIdentity = Dictionary(
            snapshot.candidates.compactMap { item -> (String, CapturedMenuBarItem)? in
                guard item.isMovable, savedIdentities.contains(item.stableIdentity) else {
                    return nil
                }
                return (item.stableIdentity, item)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let expectedWidths = savedIdentityOrder.compactMap {
            savedItemsByIdentity[$0].flatMap { item in
                isValidStartupFrame(item.originalFrame) ? item.originalFrame.width : nil
            }
        }
        guard expectedWidths.count == savedIdentityOrder.count else {
            return false
        }

        let requiredWidth = expectedWidths.reduce(0, +)
        let availableWidth = snapshot.controlFrame.minX - snapshot.dividerFrame.maxX
        let tolerance: CGFloat = 2
        return availableWidth >= requiredWidth - tolerance
    }

    private func startupLayoutSnapshot(
        savedIdentityOrder: [String]
    ) -> StartupLayoutSnapshot? {
        guard
            let dividerFrame = menuBarHider.dividerFrame,
            let controlFrame = menuBarHider.controlFrame,
            isValidStartupFrame(dividerFrame),
            isValidStartupFrame(controlFrame)
        else {
            return nil
        }

        let candidates = captureService.discoverMenuBarItems()
        let savedIdentities = Set(savedIdentityOrder)
        let savedItemsByIdentity = Dictionary(
            candidates.compactMap { item -> (String, CapturedMenuBarItem)? in
                guard item.isMovable, savedIdentities.contains(item.stableIdentity) else {
                    return nil
                }
                return (item.stableIdentity, item)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let savedGeometry = savedIdentityOrder.map { identity in
            guard let item = savedItemsByIdentity[identity],
                  isValidStartupFrame(item.originalFrame)
            else {
                return "\(identity)=missing"
            }
            return "\(identity)=\(startupFrameSignature(item.originalFrame))"
        }
        let signature = [
            startupFrameSignature(dividerFrame),
            startupFrameSignature(controlFrame),
            savedGeometry.joined(separator: ";")
        ].joined(separator: "|")
        return StartupLayoutSnapshot(
            candidates: candidates,
            dividerFrame: dividerFrame,
            controlFrame: controlFrame,
            signature: signature
        )
    }

    private func startupAppendPlan(
        from snapshot: StartupLayoutSnapshot,
        savedIdentityOrder: [String]
    ) -> [String]? {
        let savedIdentities = Set(savedIdentityOrder)
        let savedItemsByIdentity = Dictionary(
            snapshot.candidates.compactMap { item -> (String, CapturedMenuBarItem)? in
                guard item.isMovable, savedIdentities.contains(item.stableIdentity) else {
                    return nil
                }
                return (item.stableIdentity, item)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let expectedPresentOrder = savedIdentityOrder.filter {
            savedItemsByIdentity[$0] != nil
        }
        guard expectedPresentOrder.count == savedIdentityOrder.count else {
            return nil
        }
        guard !expectedPresentOrder.isEmpty else { return [] }

        let tolerance: CGFloat = 2
        let actualResidentOrder = expectedPresentOrder.compactMap { identity -> (String, CGFloat)? in
            guard let item = savedItemsByIdentity[identity],
                  isValidStartupFrame(item.originalFrame),
                  captureService.isFrameOnScreen(item.originalFrame),
                  item.originalFrame.minX >= snapshot.dividerFrame.maxX - tolerance,
                  item.originalFrame.maxX <= snapshot.controlFrame.minX + tolerance,
                  menuBarHider.isResidentFrameSafe(
                      item.originalFrame,
                      before: snapshot.controlFrame
                  )
            else {
                return nil
            }
            return (identity, item.originalFrame.minX)
        }
        .sorted { $0.1 < $1.1 }
        .map(\.0)

        var visibleSearchStart = 0
        var retainedPrefixCount = 0
        for identity in expectedPresentOrder {
            guard let visibleIndex = actualResidentOrder[visibleSearchStart...].firstIndex(of: identity) else {
                break
            }
            retainedPrefixCount += 1
            visibleSearchStart = visibleIndex + 1
        }

        return Array(expectedPresentOrder.dropFirst(retainedPrefixCount))
    }

    private func isValidStartupFrame(_ frame: CGRect) -> Bool {
        frame.width > 0 &&
            frame.height > 0 &&
            frame.minX.isFinite &&
            frame.maxX.isFinite &&
            frame.minY.isFinite &&
            frame.maxY.isFinite
    }

    private func isStartupResident(
        _ item: CapturedMenuBarItem,
        in snapshot: StartupLayoutSnapshot
    ) -> Bool {
        let tolerance: CGFloat = 2
        return isValidStartupFrame(item.originalFrame) &&
            captureService.isFrameOnScreen(item.originalFrame) &&
            item.originalFrame.minX >= snapshot.dividerFrame.maxX - tolerance &&
            item.originalFrame.maxX <= snapshot.controlFrame.minX + tolerance &&
            menuBarHider.isResidentFrameSafe(
                item.originalFrame,
                before: snapshot.controlFrame
            )
    }

    private func startupFrameSignature(_ frame: CGRect) -> String {
        [frame.minX, frame.minY, frame.width, frame.height]
            .map { String(format: "%.1f", $0) }
            .joined(separator: ",")
    }

    /// Bartender-style indexing: a hosted Item-0 can be identified reliably
    /// after it is moved into the safe slot immediately before PABar.Control.
    /// Cycle only unresolved items through that slot, then reconstruct the
    /// exact native zones and relative order captured before the first move.
    private func indexUnresolvedMenuExtrasIfNeeded(
        from expectedItems: [CapturedMenuBarItem]
    ) async -> MenuExtraIndexingResult {
        guard menuBarHider.isCollapsed else { return .notNeeded }
        let expectedIDs = Set(expectedItems.map(\.id))
        guard expectedIDs.count == expectedItems.count,
              let original = nativeMenuExtraIndexingSnapshot(
                  expectedIDs: expectedIDs
              )
        else {
            return .notNeeded
        }

        let targetIDs = (
            original.hiddenOrder + original.collectedOrder + original.visibleOrder
        ).filter { id in
            original.itemsByID[id].map(needsSafeSlotIndexing) == true
        }
        guard !targetIDs.isEmpty else { return .notNeeded }
        var indexedIDs = Set<CGWindowID>()

        guard menuBarHider.setHiddenItemsRevealed(true),
              menuBarHider.setCollapsed(false)
        else {
            store.lastError = "无法展开菜单栏以识别未命名项目。"
            return .failed
        }
        store.systemItemsCollapsed = false
        try? await Task.sleep(for: .milliseconds(80))

        for id in targetIDs {
            guard !Task.isCancelled,
                  let current = nativeMenuExtraIndexingSnapshot(
                      expectedIDs: expectedIDs
                  ),
                  let liveItem = current.itemsByID[id]
            else {
                return await finishMenuExtraIndexing(
                    original,
                    indexedIDs: indexedIDs
                )
            }

            // Another reliable AX pass may have resolved the item as a side
            // effect of revealing the native bar. Do not move it again.
            guard needsSafeSlotIndexing(liveItem) else { continue }

            let frame = liveItem.originalFrame
            let isAlreadySafe = current.zonesByID[id] == .visible &&
                captureService.isFrameOnScreen(frame) &&
                menuBarHider.isResidentFrameSafe(
                    frame,
                    before: menuBarHider.controlFrame
                )

            if !isAlreadySafe {
                guard await moveSystemItemWhileRevealed(
                    liveItem,
                    to: .visible,
                    exactOrder: true,
                    forceMove: true
                ) else {
                    return await finishMenuExtraIndexing(
                        original,
                        indexedIDs: indexedIDs
                    )
                }
                try? await Task.sleep(for: .milliseconds(40))
            }

            if captureService.indexMenuExtraFromSafeSlot(for: id) {
                indexedIDs.insert(id)
            }
            let refreshedItem = captureService.discoverMenuBarItems()
                .first(where: { $0.id == id }) ?? liveItem
            _ = captureService.recaptureRetinaGlyphFromSafeSlot(
                for: refreshedItem
            )

            // Return a collected target immediately so the safe slot remains
            // available to the next unresolved item. The final pass below
            // restores the original order of the whole zone.
            if let originalZone = original.zonesByID[id],
               originalZone == .collected || originalZone == .hidden,
               let movedFrame = captureService.frame(for: id),
               menuBarHider.isOnVisibleSide(movedFrame) {
                guard
                    let refreshedItem = captureService.discoverMenuBarItems()
                        .first(where: { $0.id == id }),
                    let destination = destinationPoint(
                        for: refreshedItem,
                        destination: originalZone == .hidden ? .hidden : .collected
                    ),
                    await moveSystemItemWhileRevealed(
                        refreshedItem,
                        to: originalZone == .hidden ? .hidden : .collected,
                        point: destination,
                        exactOrder: true,
                        forceMove: true
                    )
                else {
                    return await finishMenuExtraIndexing(
                        original,
                        indexedIDs: indexedIDs
                    )
                }
            }
        }

        return await finishMenuExtraIndexing(
            original,
            indexedIDs: indexedIDs
        )
    }

    private func finishMenuExtraIndexing(
        _ original: MenuExtraIndexingSnapshot,
        indexedIDs: Set<CGWindowID>
    ) async -> MenuExtraIndexingResult {
        guard await restoreMenuExtraIndexingLayout(original) else {
            _ = menuBarHider.setCollapsed(false)
            _ = menuBarHider.setHiddenItemsRevealed(true)
            store.systemItemsCollapsed = menuBarHider.isCollapsed
            store.lastError = "菜单项识别已停止；无法确认原有顺序，已保持菜单栏展开供你检查。"
            return .failed
        }
        return .restored(indexedIDs)
    }

    private func restoreMenuExtraIndexingLayout(
        _ original: MenuExtraIndexingSnapshot
    ) async -> Bool {
        let expectedIDs = Set(original.itemsByID.keys)
        if menuBarHider.isCollapsed {
            guard menuBarHider.setHiddenItemsRevealed(true),
                  menuBarHider.setCollapsed(false)
            else { return false }
            store.systemItemsCollapsed = false
            try? await Task.sleep(for: .milliseconds(60))
        } else if !menuBarHider.areHiddenItemsRevealed {
            guard menuBarHider.setHiddenItemsRevealed(true) else { return false }
            try? await Task.sleep(for: .milliseconds(60))
        }

        guard var current = nativeMenuExtraIndexingSnapshot(
            expectedIDs: expectedIDs
        ) else { return false }

        // First put every movable item back on its original side.
        for id in original.collectedOrder where current.zonesByID[id] != .collected {
            guard
                let item = current.itemsByID[id],
                let destination = menuBarHider.collectionDestination,
                await moveSystemItemWhileRevealed(
                    item,
                    to: .collected,
                    point: destination,
                    exactOrder: true,
                    forceMove: true
                ),
                let refreshed = nativeMenuExtraIndexingSnapshot(
                    expectedIDs: expectedIDs
                )
            else { return false }
            current = refreshed
        }

        for id in original.hiddenOrder where current.zonesByID[id] != .hidden {
            guard
                let item = current.itemsByID[id],
                let destination = menuBarHider.alwaysHiddenDestination(
                    for: captureService.frame(for: id)?.width ?? item.originalFrame.width
                ),
                await moveSystemItemWhileRevealed(
                    item,
                    to: .hidden,
                    point: destination,
                    exactOrder: true,
                    forceMove: true
                ),
                let refreshed = nativeMenuExtraIndexingSnapshot(
                    expectedIDs: expectedIDs
                )
            else { return false }
            current = refreshed
        }

        for id in original.visibleOrder where current.zonesByID[id] != .visible {
            guard
                let item = current.itemsByID[id],
                await moveSystemItemWhileRevealed(
                    item,
                    to: .visible,
                    exactOrder: true,
                    forceMove: true
                ),
                let refreshed = nativeMenuExtraIndexingSnapshot(
                    expectedIDs: expectedIDs
                )
            else { return false }
            current = refreshed
        }

        guard Set(current.collectedOrder) == Set(original.collectedOrder),
              Set(current.hiddenOrder) == Set(original.hiddenOrder),
              Set(current.visibleOrder) == Set(original.visibleOrder)
        else { return false }

        // Moving only the unmatched suffix avoids pointlessly dragging every
        // item when indexing changed just one insertion position.
        let collectedSuffix = minimalNativeReorderSuffix(
            desired: original.collectedOrder,
            actual: current.collectedOrder
        )
        for id in collectedSuffix {
            guard
                let item = current.itemsByID[id],
                let destination = menuBarHider.collectionDestination,
                await moveSystemItemWhileRevealed(
                    item,
                    to: .collected,
                    point: destination,
                    exactOrder: true,
                    forceMove: true
                ),
                let refreshed = nativeMenuExtraIndexingSnapshot(
                    expectedIDs: expectedIDs
                )
            else { return false }
            current = refreshed
        }

        let hiddenSuffix = minimalNativeReorderSuffix(
            desired: original.hiddenOrder,
            actual: current.hiddenOrder
        )
        for id in hiddenSuffix {
            guard
                let item = current.itemsByID[id],
                let destination = menuBarHider.alwaysHiddenDestination(
                    for: captureService.frame(for: id)?.width ?? item.originalFrame.width
                ),
                await moveSystemItemWhileRevealed(
                    item,
                    to: .hidden,
                    point: destination,
                    exactOrder: true,
                    forceMove: true
                ),
                let refreshed = nativeMenuExtraIndexingSnapshot(
                    expectedIDs: expectedIDs
                )
            else { return false }
            current = refreshed
        }

        let visibleSuffix = minimalNativeReorderSuffix(
            desired: original.visibleOrder,
            actual: current.visibleOrder
        )
        for id in visibleSuffix {
            guard
                let item = current.itemsByID[id],
                await moveSystemItemWhileRevealed(
                    item,
                    to: .visible,
                    exactOrder: true,
                    forceMove: true
                ),
                let refreshed = nativeMenuExtraIndexingSnapshot(
                    expectedIDs: expectedIDs
                )
            else { return false }
            current = refreshed
        }

        guard current.collectedOrder == original.collectedOrder,
              current.hiddenOrder == original.hiddenOrder,
              current.visibleOrder == original.visibleOrder,
              current.fixedOrder == original.fixedOrder,
              menuBarHider.setHiddenItemsRevealed(false),
              menuBarHider.setCollapsed(true)
        else { return false }
        store.systemItemsCollapsed = true
        try? await Task.sleep(for: .milliseconds(100))

        guard let final = nativeMenuExtraIndexingSnapshot(
            expectedIDs: expectedIDs
        ) else { return false }
        return final.collectedOrder == original.collectedOrder &&
            final.hiddenOrder == original.hiddenOrder &&
            final.visibleOrder == original.visibleOrder &&
            final.fixedOrder == original.fixedOrder
    }

    private func nativeMenuExtraIndexingSnapshot(
        expectedIDs: Set<CGWindowID>? = nil
    ) -> MenuExtraIndexingSnapshot? {
        guard let dividerFrame = menuBarHider.dividerFrame,
              let alwaysHiddenDividerFrame = menuBarHider.alwaysHiddenDividerFrame
        else { return nil }
        let items = captureService.discoverMenuBarItems()
        var itemsByID: [CGWindowID: CapturedMenuBarItem] = [:]
        var zonesByID: [CGWindowID: MenuExtraIndexingZone] = [:]
        var positionsByID: [CGWindowID: CGFloat] = [:]

        for item in items {
            guard itemsByID[item.id] == nil,
                  isValidStartupFrame(item.originalFrame)
            else { return nil }
            itemsByID[item.id] = item
            positionsByID[item.id] = item.originalFrame.minX

            if !item.isMovable {
                zonesByID[item.id] = .fixed
            } else if item.originalFrame.midX > dividerFrame.maxX {
                zonesByID[item.id] = .visible
            } else if item.originalFrame.midX > alwaysHiddenDividerFrame.maxX,
                      item.originalFrame.midX < dividerFrame.minX {
                zonesByID[item.id] = .collected
            } else if item.originalFrame.midX < alwaysHiddenDividerFrame.minX {
                zonesByID[item.id] = .hidden
            } else {
                return nil
            }
        }

        if let expectedIDs, Set(itemsByID.keys) != expectedIDs {
            return nil
        }

        func orderedIDs(in zone: MenuExtraIndexingZone) -> [CGWindowID] {
            zonesByID.compactMap { id, itemZone -> (CGWindowID, CGFloat)? in
                guard itemZone == zone, let x = positionsByID[id] else { return nil }
                return (id, x)
            }
            .sorted { lhs, rhs in
                lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 < rhs.1
            }
            .map(\.0)
        }

        return MenuExtraIndexingSnapshot(
            itemsByID: itemsByID,
            zonesByID: zonesByID,
            collectedOrder: orderedIDs(in: .collected),
            hiddenOrder: orderedIDs(in: .hidden),
            visibleOrder: orderedIDs(in: .visible),
            fixedOrder: orderedIDs(in: .fixed)
        )
    }

    private func needsSafeSlotIndexing(_ item: CapturedMenuBarItem) -> Bool {
        guard item.isMovable, item.windowName == "Item-0" else { return false }
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return name.isEmpty || [
            "系统项目",
            "菜单栏项目",
            "item-0",
            "控制中心",
            "control center",
            "statusitem",
            "hisitem",
            "rhsitem",
            "eitem"
        ].contains(name)
    }

    /// Refresh identity/name/frame metadata after indexing, preferring the
    /// new session glyph captured from the visible Retina safe slot.
    private func refreshCapturedMetadataPreservingImages(
        authorizingIdentityTransitionsFor authorizedIDs: Set<CGWindowID>
    ) {
        let previousByID = Dictionary(
            store.capturedSystemItems.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let discoveredItems = captureService.discoverMenuBarItems()
        let previousImages = discoveredItems.reduce(
            into: [String: NSImage]()
        ) { images, item in
            guard let previous = previousByID[item.id],
                  let image = previous.image,
                  previous.stableIdentity == item.stableIdentity ||
                    authorizedIDs.contains(item.id)
            else { return }
            if MenuBarLayoutRecord.isPersistableIdentity(previous.stableIdentity) ||
                authorizedIDs.contains(item.id) {
                images[previous.stableIdentity] = image
            }
            if MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity) ||
                authorizedIDs.contains(item.id) {
                images[item.stableIdentity] = image
            }
        }
        let refreshedItems = captureService.captureVisibleImages(
            for: discoveredItems,
            preservingImages: previousImages
        ).map { item -> CapturedMenuBarItem in
            var updated = item
            updated.isCollected = isActuallyCollected(item)
            return updated
        }
        store.replaceCapturedSystemItems(
            refreshedItems,
            authorizingIdentityTransitionsFor: authorizedIDs
        )
    }

    private func moveSystemItemWhileRevealed(
        _ item: CapturedMenuBarItem,
        to destination: SystemItemDestination,
        point: CGPoint? = nil,
        exactOrder: Bool = false,
        forceMove: Bool = false
    ) async -> Bool {
        guard !menuBarHider.isCollapsed, item.isMovable else { return false }

        try? await Task.sleep(for: .milliseconds(40))
        if !forceMove,
           await waitForSystemItem(item, destination: destination, afterCollapse: false) {
            return true
        }

        guard let target = point ?? destinationPoint(for: item, destination: destination) else {
            store.lastError = "无法定位 PABar 菜单栏分隔线，未移动“\(item.name)”。"
            return false
        }
        guard await captureService.moveMenuBarItem(
            item,
            destination: target,
            exactOrder: exactOrder,
            moveDestination: captureMoveDestination(for: destination)
        ) else {
            store.lastError = "无法移动“\(item.name)”。请在系统设置中允许 PABar 使用辅助功能后重试。"
            return false
        }
        guard await waitForSystemItem(item, destination: destination, afterCollapse: false) else {
            store.lastError = "移动“\(item.name)”后未检测到它位于目标分区。"
            return false
        }
        return true
    }

    /// AppKit may place a newly launched status item in any PABar section and
    /// push an existing item across either divider. Reapply the saved physical
    /// zone before restoring explicit pins, so a native reflow can never turn
    /// into a new user preference.
    private func reconcileCollectedLayoutIntents() async {
        let requestedItemsByZone: [(MenuBarLayoutZone, [CapturedMenuBarItem])] = [
            (.hidden, store.capturedItems(in: .hidden)),
            (.collected, store.capturedItems(in: .collected))
        ]
        let hasMisplacedItem = requestedItemsByZone.contains { zone, items in
            items.contains { item in
                item.isMovable && !isActuallyInNonVisibleZone(item, zone: zone)
            }
        }
        guard hasMisplacedItem else { return }

        // Keep both dividers open for the whole repair. Opening and closing
        // them once per item made startup migration slow and, more
        // importantly, allowed the next item to be classified against an
        // intermediate collapsed layout. With both anchors visible, moving an
        // item immediately before the requested divider creates the real
        // three-way native order:
        // hidden items -> permanent divider -> collected items -> divider.
        guard menuBarHider.setHiddenItemsRevealed(true),
              menuBarHider.setCollapsed(false)
        else {
            store.lastError = "无法展开菜单栏以恢复已保存的收纳分区。"
            return
        }
        store.systemItemsCollapsed = false
        try? await Task.sleep(for: .milliseconds(70))

        var firstFailure: String?
        for (zone, requestedItems) in requestedItemsByZone {
            let destination: SystemItemDestination = zone == .hidden
                ? .hidden
                : .collected

            // `capturedItems(in:)` is native left-to-right. Appending each
            // item at its divider edge in that order also restores the saved
            // order without a second broad reorder pass.
            for requestedItem in requestedItems where requestedItem.isMovable {
                guard !Task.isCancelled else { break }
                guard !isActuallyInNonVisibleZone(requestedItem, zone: zone) else {
                    continue
                }

                // Do not consume a recycled WindowID after an awaited move.
                // A later refresh can safely retry once the identity is known.
                guard let liveItem = captureService.discoverMenuBarItems().first(where: {
                    $0.id == requestedItem.id &&
                        $0.stableIdentity == requestedItem.stableIdentity
                }) else {
                    continue
                }

                let moved = await moveSystemItemWhileRevealed(
                    liveItem,
                    to: destination,
                    exactOrder: false,
                    forceMove: true
                )
                if !moved, firstFailure == nil {
                    firstFailure = store.lastError
                }
            }
        }

        let hidPermanentItems = menuBarHider.setHiddenItemsRevealed(false)
        let collapsedCollectedItems = menuBarHider.setCollapsed(true)
        store.systemItemsCollapsed = menuBarHider.isCollapsed

        guard hidPermanentItems, collapsedCollectedItems else {
            store.lastError = "已恢复部分菜单栏分区，但无法重新收纳菜单栏。"
            return
        }

        if let firstFailure {
            store.lastError = firstFailure
        }
        reconcileDisplayedSystemItemStates()
    }

    private func reconcileSavedPinIntents(allowRevealFallback: Bool) async {
        var candidates = store.capturedSystemItems
        let knownIdentities = Set(candidates.map(\.stableIdentity))
        let unresolvedIdentities = proxyManager.restorableSavedIdentities.subtracting(knownIdentities)

        if allowRevealFallback, !unresolvedIdentities.isEmpty, menuBarHider.isCollapsed {
            // A collapsed divider puts the real windows off-screen, where
            // AXUIElementCopyElementAtPosition cannot expose their durable
            // title/identifier. Temporarily reveal the original items so the
            // accessibility metadata can disambiguate identical Item-0
            // windows; no proxy item is created and the divider is collapsed
            // again by each move or by the cleanup below.
            guard menuBarHider.setHiddenItemsRevealed(true),
                  menuBarHider.setCollapsed(false)
            else {
                store.lastError = "无法展开菜单栏以恢复已保存的项目；请允许 PABar 使用辅助功能后重试。"
                return
            }
            store.systemItemsCollapsed = false
            try? await Task.sleep(for: .milliseconds(50))
            candidates = captureService.discoverMenuBarItems()

            for candidate in candidates {
                guard proxyManager.isPinned(candidate) else { continue }
                store.updateCapturedSystemItemIdentity(
                    candidate.id,
                    to: candidate.stableIdentity
                )
            }
        }

        let savedItemsByIdentity = Dictionary(
            candidates.compactMap { item -> (String, CapturedMenuBarItem)? in
                guard item.isMovable, proxyManager.isPinned(item) else { return nil }
                return (item.stableIdentity, item)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let savedItems = proxyManager.restorableSavedIdentityOrder.compactMap {
            savedItemsByIdentity[$0]
        }
        for item in savedItems {
            guard !isActuallyVisible(item) else { continue }
            _ = await moveSystemItem(item, to: .visible)
        }

        if !menuBarHider.isCollapsed {
            _ = menuBarHider.setHiddenItemsRevealed(false)
            _ = menuBarHider.setCollapsed(true)
            store.systemItemsCollapsed = menuBarHider.isCollapsed
        }
    }

    private func isActuallyVisible(_ item: CapturedMenuBarItem) -> Bool {
        guard let frame = captureService.frame(for: item.id) else { return false }
        return menuBarHider.isOnVisibleSide(frame) &&
            captureService.isFrameOnScreen(frame) &&
            menuBarHider.isMenuBarFrameSafe(frame)
    }

    private func isConfirmedCollected(_ item: CapturedMenuBarItem) -> Bool {
        guard let frame = captureService.frame(for: item.id) else { return false }
        return menuBarHider.isOnCollectedSide(frame) && !captureService.isFrameOnScreen(frame)
    }

    private func isActuallyInNonVisibleZone(
        _ item: CapturedMenuBarItem,
        zone: MenuBarLayoutZone
    ) -> Bool {
        guard item.isMovable,
              let frame = captureService.frame(for: item.id)
        else { return false }

        switch zone {
        case .visible:
            return isActuallyVisible(item)
        case .collected:
            return menuBarHider.isInCollectedZone(frame)
        case .hidden:
            return menuBarHider.isInAlwaysHiddenZone(frame)
        }
    }

    private func isOnCollectedSide(_ item: CapturedMenuBarItem) -> Bool {
        guard let frame = captureService.frame(for: item.id) else { return false }
        return menuBarHider.isOnCollectedSide(frame)
    }

    private func isActuallyCollected(_ item: CapturedMenuBarItem) -> Bool {
        guard item.isMovable else { return false }
        guard captureService.frame(for: item.id) != nil else {
            return item.isCollected
        }
        return !isActuallyVisible(item)
    }

    private func reconcileDisplayedSystemItemStates() {
        for item in store.capturedSystemItems {
            guard let index = store.capturedSystemItems.firstIndex(where: { $0.id == item.id }) else {
                continue
            }
            store.capturedSystemItems[index].isCollected = item.isMovable && !isActuallyVisible(item)
        }
    }

    private func reconcileDisplayedSystemItemState(for id: CGWindowID) {
        guard
            let index = store.capturedSystemItems.firstIndex(where: { $0.id == id }),
            let frame = captureService.frame(for: id)
        else { return }

        let isDisplayed = menuBarHider.isOnVisibleSide(frame) &&
            captureService.isFrameOnScreen(frame) &&
            menuBarHider.isMenuBarFrameSafe(frame)
        store.capturedSystemItems[index].isCollected =
            store.capturedSystemItems[index].isMovable && !isDisplayed
    }

    private func moveSystemItem(
        _ item: CapturedMenuBarItem,
        to destination: SystemItemDestination
    ) async -> Bool {
        guard item.isMovable,
              menuBarHider.setHiddenItemsRevealed(true),
              menuBarHider.setCollapsed(false)
        else {
            return failSystemItemMove(
                "当前 macOS 版本不支持移动菜单栏项目；已保持菜单栏展开。"
            )
        }
        store.systemItemsCollapsed = false

        try? await Task.sleep(for: .milliseconds(40))
        var reachedDestination = systemItemHasReachedDestination(
            item,
            destination: destination,
            afterCollapse: false
        )

        if !reachedDestination {
            guard let point = destinationPoint(for: item, destination: destination) else {
                return failSystemItemMove("无法定位 PABar 菜单栏分隔线，未移动“\(item.name)”。")
            }

            let postedMove = await captureService.moveMenuBarItem(
                item,
                destination: point,
                moveDestination: captureMoveDestination(for: destination)
            )
            guard postedMove else {
                return failSystemItemMove(
                    "无法移动“\(item.name)”。请在系统设置中允许 PABar 使用辅助功能后重试。"
                )
            }

            reachedDestination = await waitForSystemItem(
                item,
                destination: destination,
                afterCollapse: false
            )
        }

        guard reachedDestination else {
            return failSystemItemMove(
                "移动“\(item.name)”后未检测到它位于目标分区。"
            )
        }

        if destination == .visible {
            let indexedIdentity = item.windowName == "Item-0" &&
                captureService.indexMenuExtraFromSafeSlot(for: item.id)
            guard
                let refreshedItem = captureService.discoverMenuBarItems()
                    .first(where: { $0.id == item.id }),
                let index = store.capturedSystemItems.firstIndex(where: {
                    $0.id == item.id
                })
            else { return failSystemItemMove("无法确认“\(item.name)”的当前菜单栏状态。") }

            let previousImage = store.capturedSystemItems[index].image
            let retinaImage = captureService.recaptureRetinaGlyphFromSafeSlot(
                for: refreshedItem
            )
            store.updateCapturedSystemItem(
                CapturedMenuBarItem(
                    id: refreshedItem.id,
                    stableIdentity: refreshedItem.stableIdentity,
                    name: refreshedItem.name,
                    windowName: refreshedItem.windowName,
                    ownerName: refreshedItem.ownerName,
                    ownerBundleIdentifier: refreshedItem.ownerBundleIdentifier,
                    ownerPID: refreshedItem.ownerPID,
                    originalFrame: refreshedItem.originalFrame,
                    image: retinaImage ?? previousImage,
                    isCollected: isActuallyCollected(refreshedItem)
                ),
                authorizingIdentityTransition: indexedIdentity
            )
        }

        guard menuBarHider.setHiddenItemsRevealed(false),
              menuBarHider.setCollapsed(true)
        else {
            return failSystemItemMove(
                "“\(item.name)”已移动，但无法恢复菜单栏收纳；已保持菜单栏展开。"
            )
        }
        store.systemItemsCollapsed = true

        guard await waitForSystemItem(
            item,
            destination: destination,
            afterCollapse: true
        ) else {
            return failSystemItemMove(
                "未能确认“\(item.name)”在收纳状态下位于目标侧。"
            )
        }

        return true
    }

    private func destinationPoint(
        for item: CapturedMenuBarItem,
        destination: SystemItemDestination
    ) -> CGPoint? {
        switch destination {
        case .visible:
            return menuBarHider.pinDestination(for: item.originalFrame.width)
        case .collected:
            return menuBarHider.collectionDestination(
                for: captureService.frame(for: item.id)?.width ?? item.originalFrame.width
            )
        case .hidden:
            return menuBarHider.alwaysHiddenDestination(
                for: captureService.frame(for: item.id)?.width ?? item.originalFrame.width
            )
        }
    }

    private func captureMoveDestination(
        for destination: SystemItemDestination
    ) -> MenuBarCaptureService.MenuBarMoveDestination {
        switch destination {
        case .visible:
            return .resident
        case .collected:
            return .collected
        case .hidden:
            return .hidden
        }
    }

    private func waitForSystemItem(
        _ item: CapturedMenuBarItem,
        destination: SystemItemDestination,
        afterCollapse: Bool
    ) async -> Bool {
        for _ in 0..<30 {
            guard !Task.isCancelled else { return false }
            if systemItemHasReachedDestination(
                item,
                destination: destination,
                afterCollapse: afterCollapse
            ) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func systemItemHasReachedDestination(
        _ item: CapturedMenuBarItem,
        destination: SystemItemDestination,
        afterCollapse: Bool
    ) -> Bool {
        guard let frame = captureService.frame(for: item.id) else {
            return false
        }

        let onTargetSide: Bool
        switch destination {
        case .visible:
            onTargetSide = menuBarHider.isOnVisibleSide(frame)
        case .collected:
            onTargetSide = menuBarHider.isInCollectedZone(frame)
        case .hidden:
            onTargetSide = menuBarHider.isInAlwaysHiddenZone(frame)
        }

        let visibilityMatches: Bool
        switch destination {
        case .visible:
            visibilityMatches = captureService.isFrameOnScreen(frame) &&
                menuBarHider.isResidentFrameSafe(frame)
        case .collected, .hidden:
            visibilityMatches = !afterCollapse || !captureService.isFrameOnScreen(frame)
        }

        return onTargetSide && visibilityMatches
    }

    private func failSystemItemMove(_ message: String) -> Bool {
        _ = menuBarHider.setHiddenItemsRevealed(false)
        let collapsed = menuBarHider.setCollapsed(true)
        store.systemItemsCollapsed = menuBarHider.isCollapsed
        if !collapsed {
            store.lastError = "\(message) 当前菜单栏无法收纳，已保持展开。"
        } else {
            store.lastError = message
        }
        reconcileDisplayedSystemItemStates()
        return false
    }

    private func scheduleInitialCapture() {
        Task {
            for delay in [450, 800, 1_400] {
                try? await Task.sleep(for: .milliseconds(delay))
                await refreshSystemItems(allowRevealFallback: false)
                if !store.capturedSystemItems.isEmpty { break }
            }
        }
    }

    private func installRuntimeMenuItemObservation() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(workspaceApplicationDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceApplicationDidTerminate(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    @objc private func workspaceApplicationDidLaunch(_ notification: Notification) {
        guard applicationStarted,
              let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication,
              application.bundleIdentifier != applicationBundleIdentifier
        else { return }
        scheduleRuntimeMenuItemRefresh()
    }

    @objc private func workspaceApplicationDidTerminate(_ notification: Notification) {
        guard applicationStarted else { return }
        scheduleRuntimeMenuItemRefresh()
    }

    /// A status item is often installed a few run-loop turns after its owning
    /// app launches. Debounce helper-process notifications, then sample twice:
    /// the first pass catches immediate changes and the second catches apps
    /// that publish their status item after startup work finishes. Runtime
    /// observation must stay read-only so an unrelated app launch never takes
    /// over the pointer to repair or restore a saved layout.
    private func scheduleRuntimeMenuItemRefresh() {
        runtimeMenuItemRefreshTask?.cancel()
        runtimeMenuItemRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.runtimeMenuItemRefreshTask = nil }

            for delay in [450, 1_100] {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self.refreshSystemItems(
                    allowRevealFallback: false,
                    allowsAutomaticIndexing: false,
                    reconcilesLayoutIntents: false
                )
            }
        }
    }

    private func refreshIfCacheIsEmpty() {
        guard store.capturedSystemItems.isEmpty else { return }
        Task { await refreshSystemItems() }
    }

    private func showQuickSearch() {
        collapseNativeReveal()
        popover.performClose(nil)
        detachedPanel?.orderOut(nil)
        quickSearchSession.reset()

        let panel: NSPanel
        if let quickSearchPanel {
            panel = quickSearchPanel
        } else {
            panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: 416),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            panel.title = "搜索菜单栏项目"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.standardWindowButton(.closeButton)?.isHidden = true
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
            panel.isReleasedWhenClosed = false
            // AppKit restores panels hidden on deactivation when the app
            // becomes active again. Dismiss this panel explicitly instead so
            // it cannot reappear above a newly opened management panel.
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.contentViewController = NSHostingController(
                rootView: MenuBarSearchPanel(
                    store: store,
                    session: quickSearchSession,
                    onActivate: { [weak self] item in
                        self?.activateQuickSearchItem(item)
                    },
                    onClose: { [weak self] in
                        self?.closeQuickSearch()
                    }
                )
            )
            panel.setContentSize(NSSize(width: 440, height: 416))
            quickSearchPanel = panel
        }

        panel.delegate = self
        installQuickSearchKeyMonitor()
        if let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let origin = NSPoint(
                x: visibleFrame.midX - panel.frame.width / 2,
                y: visibleFrame.midY - panel.frame.height / 2
            )
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        Task { [weak self] in
            await self?.refreshSystemItems(allowRevealFallback: false)
        }
    }

    private func installQuickSearchKeyMonitor() {
        guard quickSearchKeyMonitor == nil else { return }
        quickSearchKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let panel = self.quickSearchPanel,
                  panel.isKeyWindow
            else { return event }
            return self.handleQuickSearchKeyDown(event)
        }
    }

    private func handleQuickSearchKeyDown(_ event: NSEvent) -> NSEvent? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let noModifiers = flags.isEmpty || flags == [.numericPad]

        switch event.keyCode {
        case 53:
            guard noModifiers else { return event }
            closeQuickSearch()
            return nil
        case 36, 76:
            guard noModifiers else { return event }
            activateQuickSearchSelection()
            return nil
        case 126:
            guard noModifiers else { return event }
            let results = CapturedMenuBarSearch.rankedItems(
                store.capturedSystemItems,
                query: quickSearchSession.query
            )
            quickSearchSession.moveSelection(by: -1, resultCount: results.count)
            return nil
        case 125:
            guard noModifiers else { return event }
            let results = CapturedMenuBarSearch.rankedItems(
                store.capturedSystemItems,
                query: quickSearchSession.query
            )
            quickSearchSession.moveSelection(by: 1, resultCount: results.count)
            return nil
        default:
            break
        }

        guard flags.contains(.command),
              !flags.contains(.option),
              !flags.contains(.control),
              !flags.contains(.shift),
              let resultIndex = Self.quickSearchNumberKeyMap[event.keyCode]
        else { return event }

        let results = CapturedMenuBarSearch.rankedItems(
            store.capturedSystemItems,
            query: quickSearchSession.query
        )
        guard results.indices.contains(resultIndex) else { return nil }
        activateQuickSearchItem(results[resultIndex])
        return nil
    }

    private func activateQuickSearchSelection() {
        let results = CapturedMenuBarSearch.rankedItems(
            store.capturedSystemItems,
            query: quickSearchSession.query
        )
        guard results.indices.contains(quickSearchSession.selectedIndex) else { return }
        activateQuickSearchItem(results[quickSearchSession.selectedIndex])
    }

    private func activateQuickSearchItem(_ item: CapturedMenuBarItem) {
        prepareForSystemItemActivation()
        beginSystemItemActivation(item.id, fromGlyphOverlay: false)
    }

    private func closeQuickSearch() {
        if let quickSearchKeyMonitor {
            NSEvent.removeMonitor(quickSearchKeyMonitor)
            self.quickSearchKeyMonitor = nil
        }
        quickSearchPanel?.orderOut(nil)
        quickSearchSession.reset()
    }

    func settingsSceneDidAppear() {
        settingsSceneIsVisible = true
        setSettingsApplicationVisibility(true)
    }

    func settingsSceneDidDisappear() {
        settingsSceneIsVisible = false
        updateSettingsApplicationVisibility()
    }

    private func setSettingsApplicationVisibility(_ visible: Bool) {
        guard visible else {
            updateSettingsApplicationVisibility()
            return
        }

        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    private func updateSettingsApplicationVisibility() {
        let customWindowVisible = settingsWindowController?.window?.isVisible == true
        let permissionWindowVisible =
            screenCapturePermissionWindowController?.window?.isVisible == true ||
            accessibilityPermissionWindowController?.window?.isVisible == true
        let shouldBeRegular =
            customWindowVisible || permissionWindowVisible || settingsSceneIsVisible
        let targetPolicy: NSApplication.ActivationPolicy = shouldBeRegular ? .regular : .accessory
        guard NSApp.activationPolicy() != targetPolicy else { return }
        NSApp.setActivationPolicy(targetPolicy)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === quickSearchPanel
        else { return }

        // Defer until AppKit has completed its key-window transition. This
        // avoids re-entering orderOut from inside the resign-key callback and
        // lets a panel that immediately regains focus stay open.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self,
                  let window,
                  window === self.quickSearchPanel,
                  !window.isKeyWindow
            else { return }
            self.closeQuickSearch()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === settingsWindowController?.window
                || window === screenCapturePermissionWindowController?.window
                || window === accessibilityPermissionWindowController?.window
        else { return }

        // NSWindow is still marked visible during windowWillClose. Defer the
        // policy check until AppKit has completed the close transition.
        DispatchQueue.main.async { [weak self] in
            self?.updateSettingsApplicationVisibility()
        }
    }

    @objc private func openQuickSearchAction() {
        showQuickSearch()
    }

    private func activateSystemItem(
        _ id: CGWindowID,
        fromGlyphOverlay: Bool = false
    ) {
        prepareForSystemItemActivation()
        beginSystemItemActivation(id, fromGlyphOverlay: fromGlyphOverlay)
    }

    private func prepareForSystemItemActivation() {
        popover.performClose(nil)
        detachedPanel?.orderOut(nil)
        closeQuickSearch()
    }

    private func beginSystemItemActivation(
        _ id: CGWindowID,
        fromGlyphOverlay: Bool
    ) {
        guard ensureAccessibilityAuthorization() else { return }
        guard
            systemItemActivationTask == nil,
            let item = store.capturedSystemItems.first(where: { $0.id == id })
        else { return }

        systemItemActivationTask = Task { [weak self] in
            guard let self else { return }
            await self.performBartenderStyleActivation(
                item,
                fromGlyphOverlay: fromGlyphOverlay
            )
            self.systemItemActivationTask = nil
        }
    }

    private func performBartenderStyleActivation(
        _ item: CapturedMenuBarItem,
        fromGlyphOverlay: Bool
    ) async {
        if fromGlyphOverlay {
            // Let the overlay's physical mouse-up leave AppKit's dispatch
            // stack before native menu tracking begins. One sub-frame pause
            // prevents that same mouse-up from immediately closing the menu.
            try? await Task.sleep(for: .milliseconds(12))
        } else {
            // Let the manager card's mouse-up finish before native menu tracking.
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled else { return }

        // Glyph overlays exist only while the native bar is already revealed.
        // They therefore need no move/restore transaction and no long-lived
        // popup tracking task. Keeping that tracking task alive used to drop
        // the next icon click for up to a few seconds after a menu closed.
        if fromGlyphOverlay, !menuBarHider.isCollapsed {
            let activated = captureService.activate(item)
            if !activated {
                store.lastError = "需要在系统设置中允许 PABar 使用辅助功能；授权后请再点一次。"
            }
            return
        }

        // Fixed system items cannot be moved, but they remain directly
        // activatable in the native menu bar. Keep their activation path
        // independent from the collection/reveal movement flow.
        guard item.isMovable else {
            _ = await activateAndTrackNativeMenu(item)
            return
        }

        let wasCollapsed = menuBarHider.isCollapsed
        guard wasCollapsed else {
            _ = await activateAndTrackNativeMenu(item)
            return
        }

        // A resident item is already clickable even while the divider is
        // collapsed. Activate it in place instead of revealing every
        // collected item first.
        if let currentFrame = captureService.frame(for: item.id),
           captureService.isFrameOnScreen(currentFrame),
           menuBarHider.isOnVisibleSide(currentFrame),
           menuBarHider.isMenuBarFrameSafe(currentFrame) {
            let activated = await activateAndTrackNativeMenu(item)
            if !activated {
                store.lastError = "需要在系统设置中允许 PABar 使用辅助功能；授权后请再点一次。"
            }
            return
        }

        let activationZone = store.layoutZone(for: item)
        _ = menuBarHider.setHiddenItemsRevealed(activationZone == .hidden)
        _ = menuBarHider.setCollapsed(false)
        try? await Task.sleep(for: .milliseconds(35))

        // Fast path used for normal Bartender-style activation: changing the
        // divider length makes the real item clickable almost immediately.
        // No item reorder or pointer movement is needed when it fits on screen.
        if let revealedFrame = captureService.frame(for: item.id),
           captureService.isFrameOnScreen(revealedFrame),
           menuBarHider.isMenuBarFrameSafe(revealedFrame) {
            let activated = await activateAndTrackNativeMenu(item)
            _ = menuBarHider.setHiddenItemsRevealed(false)
            _ = menuBarHider.setCollapsed(true)
            store.systemItemsCollapsed = menuBarHider.isCollapsed
            if !activated {
                store.lastError = "需要在系统设置中允许 PABar 使用辅助功能；授权后请再点一次。"
            }
            return
        }

        var movedAcrossDivider = false
        if let currentFrame = captureService.frame(for: item.id),
           menuBarHider.isOnVisibleSide(currentFrame),
           menuBarHider.isMenuBarFrameSafe(currentFrame) {
            movedAcrossDivider = true
        } else if let destination = menuBarHider.pinDestination(for: item.originalFrame.width) {
            let postedMove = await captureService.moveMenuBarItem(
                item,
                destination: destination,
                moveDestination: .resident
            )
            try? await Task.sleep(for: .milliseconds(35))
            if postedMove,
               let movedFrame = captureService.frame(for: item.id),
               menuBarHider.isOnVisibleSide(movedFrame),
               menuBarHider.isResidentFrameSafe(movedFrame) {
                movedAcrossDivider = true
            }
        }

        if movedAcrossDivider {
            _ = menuBarHider.setHiddenItemsRevealed(false)
            _ = menuBarHider.setCollapsed(true)
            try? await Task.sleep(for: .milliseconds(35))
        }

        let activated = await activateAndTrackNativeMenu(item)

        if movedAcrossDivider {
            _ = menuBarHider.setHiddenItemsRevealed(true)
            _ = menuBarHider.setCollapsed(false)
            try? await Task.sleep(for: .milliseconds(35))
            var restored = false
            let restoreDestination: SystemItemDestination = activationZone == .hidden
                ? .hidden
                : .collected
            if let destination = destinationPoint(for: item, destination: restoreDestination) {
                let postedMove = await captureService.moveMenuBarItem(
                    item,
                    destination: destination,
                    moveDestination: captureMoveDestination(
                        for: restoreDestination
                    )
                )
                try? await Task.sleep(for: .milliseconds(35))
                if postedMove,
                   let restoredFrame = captureService.frame(for: item.id),
                   activationZone == .hidden
                    ? menuBarHider.isInAlwaysHiddenZone(restoredFrame)
                    : menuBarHider.isInCollectedZone(restoredFrame) {
                    restored = true
                }
            }

            if restored {
                _ = menuBarHider.setHiddenItemsRevealed(false)
                _ = menuBarHider.setCollapsed(true)
            } else {
                // Fail open: leaving everything visible is safer than trapping
                // the selected item or PABar itself behind an unknown boundary.
                store.systemItemsCollapsed = false
                store.lastError = "这个菜单栏项目无法安全移回收纳区，已暂时展开全部项目。"
            }
        } else {
            // Non-movable items use the expanded bar as the compatibility path.
            _ = menuBarHider.setHiddenItemsRevealed(false)
            _ = menuBarHider.setCollapsed(true)
        }

        if !activated {
            store.lastError = "需要在系统设置中允许 PABar 使用辅助功能；授权后请再点一次。"
        }
        store.systemItemsCollapsed = menuBarHider.isCollapsed
    }

    private func activateAndTrackNativeMenu(_ item: CapturedMenuBarItem) async -> Bool {
        let existingMenuWindows = menuWindowRelocator.visibleMenuWindowIDs()
        let succeeded = captureService.activate(item)
        guard succeeded else { return false }

        if let menuID = await menuWindowRelocator.newMenuWindowID(since: existingMenuWindows) {
            await menuWindowRelocator.waitForMenuToClose(menuID)
        } else {
            // Toggle-style items may not create a menu window at all.
            try? await Task.sleep(for: .milliseconds(700))
        }
        return true
    }

    private func pinSystemItem(_ id: CGWindowID) {
        enqueueSystemItemOperation { @MainActor [weak self] in
            guard
                let self,
                self.ensureAccessibilityAuthorization(),
                let item = self.store.capturedSystemItems.first(where: { $0.id == id }),
                item.isMovable
            else { return }

            guard await self.pinSystemItemNow(item, preserveRequestedLayoutOrder: false) else {
                return
            }
            self.commitNativeLayout(id, to: .visible)
        }
    }

    /// Native layout requests are serialized with the existing pin/collect
    /// operations. The logical zone is committed only after geometry confirms
    /// the requested destination or confirms an already-collected item.
    func moveSystemItemToLayout(
        _ id: CGWindowID,
        to zone: MenuBarLayoutZone,
        at requestedIndex: Int? = nil
    ) {
        enqueueSystemItemOperation { @MainActor [weak self] in
            guard
                let self,
                let item = self.store.capturedSystemItems.first(where: { $0.id == id })
            else { return }

            guard item.isMovable else {
                self.store.lastError = item.capability.fixedMessage ?? "由 macOS 固定的项目无法移动。"
                return
            }

            guard self.ensureAccessibilityAuthorization() else { return }

            let succeeded: Bool
            switch zone {
            case .visible:
                succeeded = await self.pinSystemItemNow(
                    item,
                    preserveRequestedLayoutOrder: true
                )
            case .collected:
                succeeded = await self.collectSystemItemNow(
                    item,
                    preserveRequestedLayoutOrder: true,
                    destination: .collected
                )
            case .hidden:
                succeeded = await self.collectSystemItemNow(
                    item,
                    preserveRequestedLayoutOrder: true,
                    destination: .hidden
                )
            }
            guard succeeded else { return }
            self.commitNativeLayout(id, to: zone, at: requestedIndex)
        }
    }

    /// The manager presents the native menu bar from right to left. Convert a
    /// card drop back into the model's native left-to-right order, then use
    /// the same serialized layout transaction as the settings page so the
    /// panel can never get ahead of the real menu bar.
    private func reorderSystemItemFromPanel(
        _ sourceID: CGWindowID,
        relativeTo targetID: CGWindowID,
        insertAfterTarget: Bool
    ) {
        enqueueSystemItemOperation { @MainActor [weak self] in
            guard let self else { return }
            var draft = self.store.currentMenuBarLayoutDraft()
            guard
                sourceID != targetID,
                let sourceZone = draft.zone(for: sourceID),
                sourceZone == draft.zone(for: targetID),
                let source = self.store.capturedSystemItems.first(where: { $0.id == sourceID }),
                let target = self.store.capturedSystemItems.first(where: { $0.id == targetID }),
                source.isMovable,
                target.isMovable
            else { return }

            var panelOrder = Array(draft.ids(in: sourceZone).reversed())
            panelOrder.removeAll { $0 == sourceID }
            guard let targetIndex = panelOrder.firstIndex(of: targetID) else { return }
            let panelIndex = targetIndex + (insertAfterTarget ? 1 : 0)
            panelOrder.insert(sourceID, at: min(panelIndex, panelOrder.count))

            let nativeOrder = Array(panelOrder.reversed())
            guard let nativeIndex = nativeOrder.firstIndex(of: sourceID) else { return }
            _ = draft.move(sourceID, to: sourceZone, at: nativeIndex)
            _ = await self.performMenuBarLayoutApply(draft)
        }
    }

    /// Apply the settings-page proposal as one awaited queue entry. Direct
    /// panel actions continue to use `moveSystemItemToLayout` above.
    func applyMenuBarLayout(_ draft: MenuBarLayoutDraft) async -> Bool {
        await enqueueSystemItemOperationAndWait { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performMenuBarLayoutApply(draft)
        }
    }

    private func performMenuBarLayoutApply(_ draft: MenuBarLayoutDraft) async -> Bool {
        store.lastError = nil
        guard ensureAccessibilityAuthorization() else { return false }
        let capturedItems = store.capturedSystemItems
        guard validateMenuBarLayoutDraft(draft, against: capturedItems) else {
            return false
        }

        let initiallyResidentTargetIDs = Set(
            capturedItems.compactMap { item -> CGWindowID? in
                guard item.isMovable,
                      draft.zone(for: item.id) == .visible,
                      isActuallyVisible(item)
                else { return nil }
                return item.id
            }
        )
        var confirmedResidentTargetIDs = initiallyResidentTargetIDs

        // Free resident safe-area capacity before asking any item to enter it.
        for item in capturedItems where item.isMovable {
            guard let targetZone = draft.zone(for: item.id), targetZone != .visible else {
                continue
            }
            guard let liveItem = store.capturedSystemItems.first(where: { $0.id == item.id }) else {
                return failMenuBarLayoutApply("菜单栏项目已更新，请刷新后重试。")
            }
            let alreadyInTargetZone = isActuallyInNonVisibleZone(
                liveItem,
                zone: targetZone
            )
            guard !alreadyInTargetZone else { continue }
            guard await collectSystemItemNow(
                liveItem,
                preserveRequestedLayoutOrder: true,
                destination: targetZone == .hidden ? .hidden : .collected
            ) else {
                return failMenuBarLayoutApply("无法移动“\(liveItem.name)”到目标分区，请重试。")
            }
            guard commitAppliedZone(liveItem.id, in: draft) else {
                return failMenuBarLayoutApply("无法记录“\(liveItem.name)”的当前布局。")
            }
        }

        // Only items whose native side is still collected need a native pin.
        // The preceding pass ensures that capacity displaced by outgoing
        // residents has already been released.
        for item in capturedItems where item.isMovable {
            guard draft.zone(for: item.id) == .visible else { continue }
            guard let liveItem = store.capturedSystemItems.first(where: { $0.id == item.id }) else {
                return failMenuBarLayoutApply("菜单栏项目已更新，请刷新后重试。")
            }
            guard !isActuallyVisible(liveItem) else { continue }
            guard await pinSystemItemNow(
                liveItem,
                preserveRequestedLayoutOrder: true
            ) else {
                return failMenuBarLayoutApply("无法显示“\(liveItem.name)”，请重试。")
            }
            guard let refreshedItem = store.capturedSystemItems.first(where: { $0.id == item.id }),
                  isActuallyVisible(refreshedItem)
            else {
                return failMenuBarLayoutApply("移动“\(liveItem.name)”后未检测到它位于目标侧。")
            }
            guard commitAppliedZone(item.id, in: draft) else {
                return failMenuBarLayoutApply("无法记录“\(liveItem.name)”的当前布局。")
            }
            confirmedResidentTargetIDs.insert(item.id)

            // A successful pin may have displaced another resident. That is
            // safe only when the displaced item was meant to leave visible.
            let unexpectedDisplacements = store.capturedSystemItems.filter { candidate in
                candidate.isMovable &&
                    draft.zone(for: candidate.id) == .visible &&
                    confirmedResidentTargetIDs.contains(candidate.id) &&
                    !isActuallyVisible(candidate)
            }
            if !unexpectedDisplacements.isEmpty {
                for displaced in unexpectedDisplacements {
                    _ = store.commitLayoutMovement(
                        displaced.id,
                        to: .collected,
                        persist: false
                    )
                }
                return failMenuBarLayoutApply("刘海右侧空间不足，已保持可重试状态。")
            }
        }

        for item in store.capturedSystemItems where item.isMovable {
            guard let targetZone = draft.zone(for: item.id) else {
                return failMenuBarLayoutApply("菜单栏项目已更新，请刷新后重试。")
            }
            if targetZone == .visible {
                guard isActuallyVisible(item) else {
                    return failMenuBarLayoutApply("未能确认“\(item.name)”位于显示区域。")
                }
            } else if !isActuallyInNonVisibleZone(item, zone: targetZone) {
                return failMenuBarLayoutApply("未能确认“\(item.name)”位于目标分区。")
            }
        }

        guard await applyCollectedNativeOrder(draft) else { return false }
        guard await applyVisibleNativeOrder(draft) else { return false }
        guard store.commitMenuBarLayoutDraft(draft) else {
            return failMenuBarLayoutApply("无法保存菜单栏布局，请刷新后重试。")
        }
        persistVisibleLayoutOrder()
        reconcileDisplayedSystemItemStates()
        return true
    }

    private func validateMenuBarLayoutDraft(
        _ draft: MenuBarLayoutDraft,
        against capturedItems: [CapturedMenuBarItem]
    ) -> Bool {
        let currentIDs = Set(capturedItems.map(\.id))
        guard capturedItems.count == currentIDs.count,
              draft.allIDs.count == capturedItems.count,
              Set(draft.allIDs) == currentIDs
        else {
            store.lastError = "菜单栏项目已更新，请刷新后重试。"
            return false
        }

        for item in capturedItems where !item.isMovable {
            guard draft.zone(for: item.id) == .visible else {
                store.lastError = item.capability.fixedMessage ?? "由 macOS 固定的项目无法移动。"
                return false
            }
        }
        return true
    }

    private func commitAppliedZone(
        _ id: CGWindowID,
        in draft: MenuBarLayoutDraft
    ) -> Bool {
        guard let zone = draft.zone(for: id),
              let index = draft.ids(in: zone).firstIndex(of: id)
        else { return false }

        let persistentIndex = draft.ids(in: zone)
            .prefix(index)
            .reduce(into: 0) { result, candidateID in
                guard let item = store.capturedSystemItems.first(where: { $0.id == candidateID }),
                      item.isMovable,
                      MenuBarLayoutRecord.isPersistableIdentity(item.stableIdentity)
                else { return }
                result += 1
            }
        return store.commitLayoutMovement(
            id,
            to: zone,
            at: persistentIndex,
            persist: false
        )
    }

    private func applyVisibleNativeOrder(_ draft: MenuBarLayoutDraft) async -> Bool {
        let desiredIDs = draft.ids(in: .visible).filter { id in
            store.capturedSystemItems.first(where: { $0.id == id })?.isMovable == true
        }
        guard let actualIDs = nativeVisibleOrder(for: desiredIDs) else {
            return failMenuBarLayoutApply("未能确认当前菜单栏项目顺序，请刷新后重试。")
        }

        let suffix = minimalNativeReorderSuffix(
            desired: desiredIDs,
            actual: actualIDs
        )
        guard !suffix.isEmpty else { return true }

        guard menuBarHider.setHiddenItemsRevealed(true),
              menuBarHider.setCollapsed(false)
        else {
            return failMenuBarLayoutApply("无法展开菜单栏以整理项目。")
        }
        store.systemItemsCollapsed = false
        try? await Task.sleep(for: .milliseconds(75))

        for id in suffix {
            guard let item = store.capturedSystemItems.first(where: { $0.id == id }) else {
                return failMenuBarLayoutApply("菜单栏项目已更新，请刷新后重试。")
            }
            guard await moveSystemItemWhileRevealed(
                item,
                to: .visible,
                exactOrder: true,
                forceMove: true
            ) else {
                return failMenuBarLayoutApply("无法按预览顺序整理“\(item.name)”。")
            }
        }

        guard menuBarHider.setHiddenItemsRevealed(false),
              menuBarHider.setCollapsed(true)
        else {
            return failMenuBarLayoutApply("项目已移动，但无法恢复菜单栏收纳。")
        }
        store.systemItemsCollapsed = true
        guard await waitForNativeVisibleOrder(desiredIDs) else {
            return failMenuBarLayoutApply("整理后未能确认菜单栏项目顺序。")
        }
        return true
    }

    /// Keep collected items between the two PABar dividers and hidden items
    /// to the left of the permanent divider. Each zone therefore has its own
    /// native insertion edge and remains independently ordered.
    private func applyCollectedNativeOrder(_ draft: MenuBarLayoutDraft) async -> Bool {
        let desiredCollected = draft.ids(in: .collected).filter { id in
            store.capturedSystemItems.first(where: { $0.id == id })?.isMovable == true
        }
        let desiredHidden = draft.ids(in: .hidden).filter { id in
            store.capturedSystemItems.first(where: { $0.id == id })?.isMovable == true
        }
        let expectedIDs = Set(desiredCollected + desiredHidden)
        guard expectedIDs.count == desiredCollected.count + desiredHidden.count else {
            return failMenuBarLayoutApply("菜单栏项目顺序发生重复，请刷新后重试。")
        }
        guard !expectedIDs.isEmpty else { return true }

        guard menuBarHider.setHiddenItemsRevealed(true),
              menuBarHider.setCollapsed(false)
        else {
            return failMenuBarLayoutApply("无法展开菜单栏以整理收纳项目。")
        }
        store.systemItemsCollapsed = false
        try? await Task.sleep(for: .milliseconds(75))

        for zone in [MenuBarLayoutZone.hidden, .collected] {
            let desired = zone == .hidden ? desiredHidden : desiredCollected
            let zoneIDs = Set(desired)
            guard let actual = nativeNonVisibleOrder(for: zoneIDs, zone: zone) else {
                return failMenuBarLayoutApply("未能确认当前\(zone.title)顺序，请刷新后重试。")
            }

            let suffix = minimalNativeReorderSuffix(desired: desired, actual: actual)
            for id in suffix {
                guard
                    let item = store.capturedSystemItems.first(where: { $0.id == id }),
                    let destination = destinationPoint(
                        for: item,
                        destination: zone == .hidden ? .hidden : .collected
                    ),
                    await moveSystemItemWhileRevealed(
                        item,
                        to: zone == .hidden ? .hidden : .collected,
                        point: destination,
                        exactOrder: true,
                        forceMove: true
                    )
                else {
                    return failMenuBarLayoutApply("无法按预览顺序整理\(zone.title)。")
                }
            }

            guard nativeNonVisibleOrder(for: zoneIDs, zone: zone) == desired else {
                return failMenuBarLayoutApply("整理后未能确认\(zone.title)顺序。")
            }
        }

        guard menuBarHider.setHiddenItemsRevealed(false),
              menuBarHider.setCollapsed(true)
        else {
            return failMenuBarLayoutApply("项目已移动，但无法恢复菜单栏收纳。")
        }
        store.systemItemsCollapsed = true
        return true
    }

    private func nativeNonVisibleOrder(
        for ids: Set<CGWindowID>,
        zone: MenuBarLayoutZone
    ) -> [CGWindowID]? {
        guard zone == .collected || zone == .hidden else { return nil }
        let positioned = ids.compactMap { id -> (CGWindowID, CGFloat)? in
            guard
                let item = store.capturedSystemItems.first(where: { $0.id == id }),
                let frame = captureService.frame(for: id),
                zone == .hidden
                    ? menuBarHider.isInAlwaysHiddenZone(frame)
                    : menuBarHider.isInCollectedZone(frame),
                item.isMovable
            else { return nil }
            return (id, frame.minX)
        }
        guard positioned.count == ids.count else { return nil }
        return positioned
            .sorted { lhs, rhs in
                lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 < rhs.1
            }
            .map(\.0)
    }

    private func nativeVisibleOrder(for ids: [CGWindowID]) -> [CGWindowID]? {
        let positioned = ids.compactMap { id -> (CGWindowID, CGFloat)? in
            guard let item = store.capturedSystemItems.first(where: { $0.id == id }),
                  isActuallyVisible(item),
                  let frame = captureService.frame(for: id)
            else { return nil }
            return (id, frame.minX)
        }
        guard positioned.count == ids.count else { return nil }
        return positioned
            .sorted { lhs, rhs in
                lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 < rhs.1
            }
            .map(\.0)
    }

    private func minimalNativeReorderSuffix(
        desired: [CGWindowID],
        actual: [CGWindowID]
    ) -> [CGWindowID] {
        var searchStart = 0
        var retainedPrefixCount = 0
        for id in desired {
            guard let index = actual[searchStart...].firstIndex(of: id) else { break }
            retainedPrefixCount += 1
            searchStart = index + 1
        }
        return Array(desired.dropFirst(retainedPrefixCount))
    }

    private func waitForNativeVisibleOrder(_ desired: [CGWindowID]) async -> Bool {
        for _ in 0..<16 {
            if nativeVisibleOrder(for: desired) == desired { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func failMenuBarLayoutApply(_ message: String) -> Bool {
        if store.lastError == nil {
            store.lastError = message
        }
        _ = menuBarHider.setHiddenItemsRevealed(false)
        _ = menuBarHider.setCollapsed(true)
        store.systemItemsCollapsed = menuBarHider.isCollapsed
        reconcileDisplayedSystemItemStates()
        return false
    }

    private func pinSystemItemNow(
        _ item: CapturedMenuBarItem,
        preserveRequestedLayoutOrder: Bool
    ) async -> Bool {
        guard item.isMovable else {
            store.lastError = item.capability.fixedMessage ?? "由 macOS 固定的项目无法移动。"
            return false
        }

        let pinPlan = residentPinPlan(for: item)
        guard pinPlan.possible else {
            _ = failSystemItemMove(
                "常驻“\(item.name)”需要的刘海右侧空间不足，且没有可安全收纳的项目。"
            )
            return false
        }

        if !preserveRequestedLayoutOrder {
            snapshotCurrentPinnedOrder()
        }
        var swappedItems: [CapturedMenuBarItem] = []
        for victim in pinPlan.victims {
            let liveIdentity = captureService.stableIdentity(for: victim)
            guard await moveSystemItem(victim, to: .collected) else {
                var itemsToRestore = swappedItems
                if isOnCollectedSide(victim) {
                    itemsToRestore.append(victim)
                }
                await restoreSwappedItems(itemsToRestore)
                _ = failSystemItemMove(
                    "无法为“\(item.name)”腾出刘海右侧空间，已恢复原有常驻状态。"
                )
                return false
            }
            proxyManager.unpin(identity: liveIdentity)
            proxyManager.unpin(victim)
            reconcileDisplayedSystemItemState(for: victim.id)
            swappedItems.append(victim)
        }

        let moved = await moveSystemItem(item, to: .visible)
        guard moved else {
            if let frame = captureService.frame(for: item.id),
               menuBarHider.isOnVisibleSide(frame) {
                _ = await moveSystemItem(item, to: .collected)
            }
            await restoreSwappedItems(swappedItems)
            _ = failSystemItemMove(
                "无法将“\(item.name)”安全放入刘海右侧，已恢复原有常驻状态。"
            )
            return false
        }

        var persistentItem = item
        persistentItem.stableIdentity = captureService.stableIdentity(for: item)
        store.updateCapturedSystemItemIdentity(
            item.id,
            to: persistentItem.stableIdentity
        )
        proxyManager.pin(persistentItem, replacing: item.stableIdentity)
        if !proxyManager.canSafelyRestore(persistentItem) {
            store.lastError = "无法为“\(item.name)”找到稳定标识；已保留当前位置，重启后不会自动移动同名项目。"
        }
        reconcileDisplayedSystemItemStates()
        return true
    }

    private func commitNativeLayout(
        _ id: CGWindowID,
        to zone: MenuBarLayoutZone,
        at requestedIndex: Int? = nil
    ) {
        // A resident pin may have safely displaced one or more movable
        // residents. Commit those logical changes only after the complete
        // native operation succeeds.
        if zone == .visible {
            let displacedItems = store.capturedSystemItems.filter { candidate in
                candidate.id != id &&
                    candidate.isMovable &&
                    store.layoutZone(for: candidate) == .visible &&
                    isActuallyCollected(candidate)
            }
            for candidate in displacedItems {
                _ = store.commitLayoutMovement(candidate.id, to: .collected)
            }
        }

        _ = store.commitLayoutMovement(id, to: zone, at: requestedIndex)
        persistVisibleLayoutOrder()
        reconcileDisplayedSystemItemStates()
    }

    private func residentPinPlan(for selectedItem: CapturedMenuBarItem) -> ResidentPinPlan {
        guard
            let dividerFrame = menuBarHider.dividerFrame,
            let controlFrame = menuBarHider.controlFrame,
            let safeArea = menuBarHider.residentSafeArea(before: controlFrame)
        else {
            return ResidentPinPlan(victims: [], possible: false)
        }

        let tolerance: CGFloat = 2
        var residentItems: [(item: CapturedMenuBarItem, frame: CGRect)] = []
        for item in store.capturedSystemItems where item.id != selectedItem.id {
            guard
                let frame = captureService.frame(for: item.id),
                captureService.isFrameOnScreen(frame),
                frame.minX >= dividerFrame.maxX - tolerance,
                frame.maxX <= controlFrame.minX + tolerance
            else { continue }
            residentItems.append((item, frame))
        }

        let selectedWidth = max(
            captureService.frame(for: selectedItem.id)?.width ?? 0,
            selectedItem.originalFrame.width
        )
        guard selectedWidth > 0 else {
            return ResidentPinPlan(victims: [], possible: false)
        }

        let availableWidth = max(
            0,
            min(controlFrame.minX, safeArea.maxX) - safeArea.minX
        )
        var remainingWidth = residentItems.reduce(selectedWidth) { partial, entry in
            partial + entry.frame.width
        }

        let sortedMovableCandidates = residentItems
            .filter { $0.item.isMovable }
            .sorted { lhs, rhs in
                let lhsUnsafe = !menuBarHider.isResidentFrameSafe(
                    lhs.frame,
                    before: controlFrame
                )
                let rhsUnsafe = !menuBarHider.isResidentFrameSafe(
                    rhs.frame,
                    before: controlFrame
                )
                if lhsUnsafe != rhsUnsafe { return lhsUnsafe }
                return lhs.frame.minX < rhs.frame.minX
            }

        var victims: [CapturedMenuBarItem] = []
        for candidate in sortedMovableCandidates {
            let hasUnsafeFixedItem = residentItems.contains { entry in
                !entry.item.isMovable &&
                    !menuBarHider.isResidentFrameSafe(entry.frame, before: controlFrame)
            }
            if hasUnsafeFixedItem { break }

            let candidateIsUnsafe = !menuBarHider.isResidentFrameSafe(
                candidate.frame,
                before: controlFrame
            )
            if remainingWidth <= availableWidth + tolerance && !candidateIsUnsafe {
                break
            }

            victims.append(candidate.item)
            remainingWidth -= candidate.frame.width
        }

        let unsafeFixedItemExists = residentItems.contains { entry in
            !entry.item.isMovable &&
                !menuBarHider.isResidentFrameSafe(entry.frame, before: controlFrame)
        }
        let remainingUnsafeMovableExists = residentItems.contains { entry in
            !victims.contains(where: { $0.id == entry.item.id }) &&
                !menuBarHider.isResidentFrameSafe(entry.frame, before: controlFrame)
        }
        let possible = !unsafeFixedItemExists &&
            !remainingUnsafeMovableExists &&
            remainingWidth <= availableWidth + tolerance
        return ResidentPinPlan(victims: possible ? victims : [], possible: possible)
    }

    private func restoreSwappedItems(_ items: [CapturedMenuBarItem]) async {
        for item in items.reversed() {
            guard await moveSystemItem(item, to: .visible) else {
                reconcileDisplayedSystemItemState(for: item.id)
                continue
            }
            var persistentItem = item
            persistentItem.stableIdentity = captureService.stableIdentity(for: item)
            proxyManager.pin(persistentItem, replacing: item.stableIdentity)
            reconcileDisplayedSystemItemState(for: item.id)
        }
        reconcileDisplayedSystemItemStates()
    }

    private func collectSystemItem(_ id: CGWindowID) {
        enqueueSystemItemOperation { @MainActor [weak self] in
            guard
                let self,
                self.ensureAccessibilityAuthorization(),
                let item = self.store.capturedSystemItems.first(where: { $0.id == id }),
                item.isMovable
            else { return }

            guard await self.collectSystemItemNow(
                item,
                preserveRequestedLayoutOrder: false
            ) else {
                return
            }
            self.commitNativeLayout(id, to: .collected)
        }
    }

    private func collectSystemItemNow(
        _ item: CapturedMenuBarItem,
        preserveRequestedLayoutOrder: Bool,
        destination: SystemItemDestination = .collected
    ) async -> Bool {
        guard item.isMovable else {
            store.lastError = item.capability.fixedMessage ?? "由 macOS 固定的项目无法移动。"
            return false
        }

        if !preserveRequestedLayoutOrder {
            snapshotCurrentPinnedOrder()
        }
        let liveIdentity = captureService.stableIdentity(for: item)
        let moved = await moveSystemItem(item, to: destination)
        // Geometry is the source of truth. If the final confirmation timed out
        // after WindowServer already put the item behind the divider, treat the
        // requested collection as successful and keep the pin intent removed.
        let confirmedCollected: Bool
        switch destination {
        case .collected:
            confirmedCollected = moved || isActuallyInNonVisibleZone(item, zone: .collected)
        case .hidden:
            confirmedCollected = moved || isActuallyInNonVisibleZone(item, zone: .hidden)
        case .visible:
            confirmedCollected = false
        }
        if confirmedCollected {
            proxyManager.unpin(identity: liveIdentity)
            proxyManager.unpin(item)
        }
        guard confirmedCollected else { return false }
        reconcileDisplayedSystemItemStates()
        return true
    }

    /// Feed the requested safe identity order into the existing startup
    /// restoration path. No speculative native broad-drag is performed.
    func persistVisibleLayoutOrder() {
        proxyManager.mergeVisibleOrder(
            store.persistableLayoutIdentities(in: .visible)
        )
    }

    private func snapshotCurrentPinnedOrder() {
        let discoveredItems = captureService.discoverMenuBarItems()
        var seen = Set<String>()
        let orderedPinnedIdentities = discoveredItems.compactMap { item -> (String, CGFloat)? in
            guard
                item.isMovable,
                proxyManager.isPinned(item),
                let frame = captureService.frame(for: item.id),
                seen.insert(item.stableIdentity).inserted
            else { return nil }
            return (item.stableIdentity, frame.minX)
        }
        .sorted { $0.1 < $1.1 }
        .map { $0.0 }

        proxyManager.mergeVisibleOrder(orderedPinnedIdentities)
    }

    private func openSettings() {
        collapseNativeReveal()
        popover.performClose(nil)
        detachedPanel?.orderOut(nil)
        setSettingsApplicationVisibility(true)
        NSApp.activate(ignoringOtherApps: true)

        if settingsWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 650),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "偏好设置"
            window.level = .normal
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(
                rootView: SettingsView(
                    store: store,
                    updateChecker: updateChecker,
                    applyMenuBarLayout: applyMenuBarLayout,
                    refreshSystemItems: refreshSystemItems
                )
                .frame(width: 760, height: 650)
            )
            window.setContentSize(NSSize(width: 760, height: 650))
            window.contentMinSize = NSSize(width: 720, height: 620)
            window.contentMaxSize = NSSize(width: 960, height: 820)
            window.delegate = self
            window.center()
            settingsWindowController = NSWindowController(window: window)
        }

        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func openSettingsAction() {
        openSettings()
    }

    @discardableResult
    private func ensureAccessibilityAuthorization() -> Bool {
        let granted = AXIsProcessTrusted()
        store.accessibilityPermissionGranted = granted
        guard granted else {
            showAccessibilityPermissionGuide()
            return false
        }
        return true
    }

    private func showScreenCapturePermissionGuide() {
        guard applicationStarted else { return }
        guard !CGPreflightScreenCaptureAccess() else {
            finishScreenCaptureAuthorization()
            return
        }

        store.screenCapturePermissionGranted = false
        accessibilityPermissionWindowController?.window?.orderOut(nil)
        setSettingsApplicationVisibility(true)
        NSApp.activate(ignoringOtherApps: true)

        if screenCapturePermissionWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 580),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "允许 PABar 读取菜单栏图标"
            window.isReleasedWhenClosed = false
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.contentViewController = NSHostingController(
                rootView: ScreenCapturePermissionGuideView(
                    resetAuthorization: { [weak self] in
                        self?.resetScreenCaptureAuthorizationAndOpenSettings()
                    },
                    openSystemSettings: { [weak self] in
                        self?.openScreenCaptureSettings()
                    },
                    checkAgain: { [weak self] in
                        self?.recheckScreenCaptureAuthorization() ?? false
                    },
                    restartApplication: { [weak self] in
                        self?.restartApplication()
                    },
                    dismiss: { [weak self] in
                        self?.closeScreenCapturePermissionGuide()
                    }
                )
            )
            window.delegate = self
            window.center()
            screenCapturePermissionWindowController = NSWindowController(window: window)
        }

        screenCapturePermissionWindowController?.showWindow(nil)
        screenCapturePermissionWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    private func showAccessibilityPermissionGuide() {
        guard applicationStarted else { return }
        guard CGPreflightScreenCaptureAccess() else {
            showScreenCapturePermissionGuide()
            return
        }
        guard !AXIsProcessTrusted() else {
            finishAccessibilityAuthorization()
            return
        }

        store.accessibilityPermissionGranted = false
        setSettingsApplicationVisibility(true)
        NSApp.activate(ignoringOtherApps: true)

        if accessibilityPermissionWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 540),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "允许 PABar 整理菜单栏"
            window.isReleasedWhenClosed = false
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.contentViewController = NSHostingController(
                rootView: AccessibilityPermissionGuideView(
                    requestAuthorization: { [weak self] in
                        self?.requestAccessibilityAuthorizationAndOpenSettings()
                    },
                    checkAgain: { [weak self] in
                        self?.recheckAccessibilityAuthorization() ?? false
                    },
                    dismiss: { [weak self] in
                        self?.closeAccessibilityPermissionGuide()
                    }
                )
            )
            window.delegate = self
            window.center()
            accessibilityPermissionWindowController = NSWindowController(window: window)
        }

        accessibilityPermissionWindowController?.showWindow(nil)
        accessibilityPermissionWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    private func resetScreenCaptureAuthorizationAndOpenSettings() {
        let bundleIdentifiers = PABarApplicationIdentity.legacyBundleIdentifiers
            + [applicationBundleIdentifier]
        for bundleIdentifier in bundleIdentifiers {
            resetScreenCaptureAuthorization(for: bundleIdentifier)
        }

        if captureService.requestPermissionIfNeeded() {
            finishScreenCaptureAuthorization()
            return
        }

        store.screenCapturePermissionGranted = false
        openScreenCaptureSettings()
    }

    private func restartApplication() {
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        relauncher.arguments = [
            "-c",
            "sleep 1.5; /usr/bin/open \"$1\"",
            "pabar-relauncher",
            Bundle.main.bundleURL.path
        ]
        relauncher.standardOutput = FileHandle.nullDevice
        relauncher.standardError = FileHandle.nullDevice

        do {
            try relauncher.run()
            NSApp.terminate(nil)
        } catch {
            store.lastError = "无法自动重启 PABar，请退出后再重新打开。"
        }
    }

    private func resetScreenCaptureAuthorization(for bundleIdentifier: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "ScreenCapture", bundleIdentifier]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            // The manual minus/plus instructions remain available when the
            // system tool refuses to reset a stale record.
        }
    }

    private func openScreenCaptureSettings() {
        guard let settingsURL = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ), NSWorkspace.shared.open(settingsURL) else {
            store.lastError = "无法打开屏幕录制设置，请手动前往“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”。"
            return
        }
    }

    private func requestAccessibilityAuthorizationAndOpenSettings() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            finishAccessibilityAuthorization()
            return
        }
        store.accessibilityPermissionGranted = false
        openAccessibilitySettings()
    }

    private func openAccessibilitySettings() {
        guard let settingsURL = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ), NSWorkspace.shared.open(settingsURL) else {
            store.lastError = "无法打开辅助功能设置，请手动前往“系统设置 → 隐私与安全性 → 辅助功能”。"
            return
        }
    }

    @discardableResult
    private func recheckScreenCaptureAuthorization() -> Bool {
        let granted = CGPreflightScreenCaptureAccess()
        store.screenCapturePermissionGranted = granted
        if granted {
            finishScreenCaptureAuthorization()
        }
        return granted
    }

    private func finishScreenCaptureAuthorization() {
        guard CGPreflightScreenCaptureAccess() else { return }
        store.screenCapturePermissionGranted = true
        closeScreenCapturePermissionGuide()
        guard AXIsProcessTrusted() else {
            store.accessibilityPermissionGranted = false
            showAccessibilityPermissionGuide()
            return
        }
        store.accessibilityPermissionGranted = true
        Task { @MainActor [weak self] in
            await self?.refreshSystemItems()
        }
    }

    private func closeScreenCapturePermissionGuide() {
        screenCapturePermissionWindowController?.window?.orderOut(nil)
        updateSettingsApplicationVisibility()
    }

    @discardableResult
    private func recheckAccessibilityAuthorization() -> Bool {
        let granted = AXIsProcessTrusted()
        store.accessibilityPermissionGranted = granted
        if granted {
            finishAccessibilityAuthorization()
        }
        return granted
    }

    private func finishAccessibilityAuthorization() {
        guard AXIsProcessTrusted() else { return }
        store.accessibilityPermissionGranted = true
        closeAccessibilityPermissionGuide()
        guard CGPreflightScreenCaptureAccess() else {
            showScreenCapturePermissionGuide()
            return
        }
        Task { @MainActor [weak self] in
            await self?.refreshSystemItems()
        }
    }

    private func closeAccessibilityPermissionGuide() {
        accessibilityPermissionWindowController?.window?.orderOut(nil)
        updateSettingsApplicationVisibility()
    }

}
