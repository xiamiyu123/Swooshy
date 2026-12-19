import AppKit
import ApplicationServices
import Foundation

@MainActor
final class DockGestureController {
    private let windowManager: WindowManager
    private let layoutEngine: WindowLayoutEngine
    private let alertPresenter: AlertPresenting
    private let gestureFeedbackPresenter: GestureFeedbackPresenting
    private let settingsStore: SettingsStore
    private let gestureTargetCaptureController: GestureTargetCaptureController
    private let registry: WindowRegistry
    private let dockProbe: DockTargetResolving
    private let titleBarProbe: TitleBarAccessibilityProbe
    private let triggerRegionOverlayController: GestureTriggerRegionOverlayController
    private let monitor: MultitouchMonitoring
    private let multitouchDeviceRestartCoordinator: MultitouchDeviceRestartCoordinator
    private var dockRecognizer = DockGestureRecognizer()
    private var dockCornerDragRecognizer = TitleBarCornerDragRecognizer()
    private var titleBarRecognizer = DockGestureRecognizer()
    private var titleBarCornerDragRecognizer = TitleBarCornerDragRecognizer()
    private var gestureTargetCaptureRecognizer = GestureTargetCaptureRecognizer()
    private var hasShownPermissionHint = false
    private var settingsObserver: NSObjectProtocol?
    private var workspaceWakeObserver: NSObjectProtocol?
#if DEBUG
    private var lastFrameLogAt = Date.distantPast
    private var lastLoggedTouchCount = -1
    private var lastLoggedHover: String?
#endif
    private var pendingTouchFrame: TrackpadTouchFrame?
    private var isProcessingTouchFrame = false
    private var monitoringState: MonitoringState?
    private var settingsWindowHoverSuppressionRequested = false
    private var isShuttingDown = false
    private let restoreHUDLeadDelay: UInt64 = 16_000_000
    private let gestureStateTimeout: TimeInterval = 30
    private var gestureStateWatchdog: Timer?
    private var gestureStateWatchdogState: GestureStateSnapshot?
    private var dockRestoreHandoffRouter = DockRestoreHandoffRouter()

    private var touchSequenceTracker = TwoFingerTouchSequenceTracker()
    // Deprecated: release-deferred state belongs to the legacy preview-mode
    // gesture flow. It remains because smooth docking, cancellation, and
    // corner-drag commit logic still branch through release-time execution.
    private var releaseDeferredGestureState = ReleaseDeferredGestureState()
    private var globalEscMonitor: Any?
    private var localEscMonitor: Any?
    private var lastTouchCount: Int = 0
    private var standardGestureTriggeredInCurrentContact = false
    private var suppressGesturesUntilTouchLift = false
    private var titleBarSessionHoverSource: TitleBarHoverSource?
    private var activeCornerDragApplication: InteractionTarget?
    private var activeCornerDragSource: CornerDragSource?
    private var activeCornerDragAction: WindowAction?
    private var activeCornerDragAnchorPoint: CGPoint?
    private var activeCornerDragTouchOrigin: CGPoint?
    private var activeCornerDragTouchReferencePoint: CGPoint?
    private var smoothDockingSession: SmoothDockingSession?
    private var smoothDockingTarget: InteractionTarget?
    // A session that has begun its restore operation and is awaiting delayed
    // teardown. Kept separate from `smoothDockingSession` so an in-flight
    // gesture update can't revive a session that is already ending.
    private var finishingSmoothDockingSession: SmoothDockingSession?
    private var finishingSmoothDockingTarget: InteractionTarget?
    // Monotonic tag identifying the current pending teardown, so a stale
    // delayed-finish task can't fire against a re-armed teardown of the same
    // session object. Incremented on every restore teardown.
    private var finishingSmoothDockingGeneration: UInt64 = 0
    private let cornerDragTranslationThreshold: CGFloat = 0.06

    private struct PendingDangerGestureConfirmation {
        enum Source {
            case dock(action: DockGestureAction, application: InteractionTarget)
            case titleBar(
                action: WindowAction,
                event: DockGestureEvent,
                anchorPoint: CGPoint,
                replacesWithTabClose: Bool
            )
        }
        let triggerGesture: DockGestureKind
        let confirmationGesture: DockGestureKind
        let source: Source
        let anchorPoint: CGPoint
        var timeoutTask: Task<Void, Never>?
    }

    private var pendingDangerGestureConfirmation: PendingDangerGestureConfirmation?

    private struct MonitoringState: Equatable {
        let dockCornerDragEnabled: Bool
        let titleBarCornerDragEnabled: Bool
        let dockGesturesEnabled: Bool
        let titleBarGesturesEnabled: Bool
        let displayMoveActionsEnabled: Bool
    }

    private struct GestureStateSnapshot: Equatable {
        enum PendingActionKind: Equatable {
            case dock
            case titleBar
            case cornerDrag
        }

        let pendingActionKind: PendingActionKind?
        let pendingGestureKind: DockGestureKind?
        let dockRecognizerCaptured: Bool
        let titleBarRecognizerCaptured: Bool
        let dockCornerDragActive: Bool
        let titleBarCornerDragActive: Bool
        let activeCornerDragProcessIdentifier: pid_t?
        let activeCornerDragAction: WindowAction?
    }

    init(
        windowManager: WindowManager,
        registry: WindowRegistry,
        dockTargetResolver: DockTargetResolving,
        layoutEngine: WindowLayoutEngine,
        alertPresenter: AlertPresenting,
        gestureFeedbackPresenter: GestureFeedbackPresenting,
        settingsStore: SettingsStore,
        gestureTargetCaptureController: GestureTargetCaptureController = GestureTargetCaptureController(),
        monitor: MultitouchMonitoring = MultitouchInputMonitor(),
        multitouchDeviceObserver: MultitouchDeviceObserving = HIDMultitouchDeviceObserver()
    ) {
        self.windowManager = windowManager
        self.dockProbe = dockTargetResolver
        self.registry = registry
        self.titleBarProbe = TitleBarAccessibilityProbe(registry: registry)
        self.layoutEngine = layoutEngine
        self.alertPresenter = alertPresenter
        self.gestureFeedbackPresenter = gestureFeedbackPresenter
        self.settingsStore = settingsStore
        self.gestureTargetCaptureController = gestureTargetCaptureController
        self.triggerRegionOverlayController = GestureTriggerRegionOverlayController()
        self.monitor = monitor
        self.multitouchDeviceRestartCoordinator = MultitouchDeviceRestartCoordinator(
            observer: multitouchDeviceObserver
        )

        monitor.onFrame = { [weak self] frame in
            MainActor.assumeIsolated {
                guard let self, !self.isShuttingDown else { return }
                self.schedule(frame: frame)
            }
        }

        observeSettings()
        observeWorkspaceWake()
        observeGestureTargetCapture()
        syncMonitoring()
        observeMultitouchDevices()
    }

    deinit {
        guard Thread.isMainThread else {
            return
        }

        MainActor.assumeIsolated {
            shutdown()
        }
    }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        invalidateGestureStateWatchdog()

        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        if let workspaceWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceWakeObserver)
            self.workspaceWakeObserver = nil
        }
        gestureTargetCaptureController.onStateChanged = nil
        gestureTargetCaptureController.cancel()
        multitouchDeviceRestartCoordinator.stop()

        pendingTouchFrame = nil
        isProcessingTouchFrame = false
        monitoringState = nil
        touchSequenceTracker.reset()
        lastTouchCount = 0
        suppressGesturesUntilTouchLift = false
        dockRecognizer = makeConfiguredRecognizer()
        dockCornerDragRecognizer = makeConfiguredCornerDragRecognizer()
        titleBarRecognizer = makeConfiguredRecognizer()
        titleBarCornerDragRecognizer = makeConfiguredCornerDragRecognizer()
        gestureTargetCaptureRecognizer.reset()
        titleBarSessionHoverSource = nil
        activeCornerDragApplication = nil
        activeCornerDragSource = nil
        activeCornerDragAction = nil
        activeCornerDragAnchorPoint = nil
        activeCornerDragTouchOrigin = nil
        activeCornerDragTouchReferencePoint = nil
        pendingDangerGestureConfirmation?.timeoutTask?.cancel()
        pendingDangerGestureConfirmation = nil
        triggerRegionOverlayController.dismiss()
        endSmoothDockingSession(restore: true)
        clearDangerGestureConfirmation()
        dockProbe.clearCache()
        titleBarProbe.clearCache()
        windowManager.shutdown()
        monitor.onFrame = nil
        monitor.stop()
        cancelPendingReleaseAction()
    }

    func showGestureTriggerRegions(settingsWindowFrame: CGRect?) {
        guard !isShuttingDown else {
            return
        }

        registry.refreshRunningApplications()

        var items: [GestureTriggerRegionOverlayItem] = []
        if settingsStore.dockGesturesEnabled {
            let dockRegions = dockProbe.currentDockTriggerRegions()
            items += dockRegions.enumerated().map { index, dockRegion in
                GestureTriggerRegionOverlayItem(
                    kind: .dock,
                    frame: dockRegion,
                    title: index == 0 ? settingsStore.localized("settings.trigger_regions.dock.title") : "",
                    detail: index == 0 ? settingsStore.localized("settings.trigger_regions.dock.detail") : ""
                )
            }
        }

        if
            settingsStore.titleBarGesturesEnabled,
            let settingsWindowFrame,
            let titleBarRegion = GestureTriggerRegionOverlayLayout.titleBarRegion(
                forWindowFrame: settingsWindowFrame,
                titleBarHeight: settingsStore.titleBarTriggerHeight
            )
        {
            items.append(
                GestureTriggerRegionOverlayItem(
                    kind: .titleBar,
                    frame: titleBarRegion,
                    title: settingsStore.localized("settings.trigger_regions.title_bar.title"),
                    detail: String(
                        format: settingsStore.localized("settings.trigger_regions.title_bar.detail"),
                        Int(SettingsStore.clampTitleBarTriggerHeight(settingsStore.titleBarTriggerHeight))
                    )
                )
            )
        }

        triggerRegionOverlayController.show(
            items: items,
            localized: settingsStore.localized
        )
    }

    private func observeSettings() {
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .settingsDidChange,
            object: settingsStore,
            queue: .main
        ) { [weak self] notification in
            let categories = notification.settingsChangeCategories
            MainActor.assumeIsolated {
                guard !categories.intersection([.gestureMonitoring, .advancedGestureBehavior]).isEmpty else {
                    return
                }

                self?.dockProbe.clearCache()
                self?.titleBarProbe.clearCache()
                self?.syncMonitoring()
            }
        }
    }

    private func observeWorkspaceWake() {
        workspaceWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWorkspaceDidWake()
            }
        }
    }

    private func observeMultitouchDevices() {
        multitouchDeviceRestartCoordinator.start(
            shouldRestart: { [weak self] in
                guard let self else {
                    return false
                }

                return !self.isShuttingDown && self.shouldMonitorTrackpad
            },
            restart: { [weak self] in
                self?.handleMultitouchDeviceConfigurationChanged()
            }
        )
    }

    private func observeGestureTargetCapture() {
        gestureTargetCaptureController.onStateChanged = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShuttingDown else { return }
                self.handleGestureTargetCaptureStateChanged()
            }
        }
    }

    func startGestureTargetCapture() {
        guard !isShuttingDown else { return }
        resetGestureStateForNewTouchSequence()
        gestureTargetCaptureRecognizer.reset()
        gestureTargetCaptureController.start()
    }

    func cancelGestureTargetCapture() {
        guard !isShuttingDown else { return }
        gestureTargetCaptureRecognizer.reset()
        gestureTargetCaptureController.cancel()
    }

    private func handleGestureTargetCaptureStateChanged() {
        gestureTargetCaptureRecognizer.reset()
        if gestureTargetCaptureController.isCapturing {
            resetGestureStateForNewTouchSequence()
        }
        applyTrackpadMonitoringState()
        syncEscMonitor()
    }

    private func handleWorkspaceDidWake() {
        guard !isShuttingDown else {
            return
        }

        DebugLog.info(DebugLog.dock, "Workspace woke; refreshing trackpad gesture monitoring")
        resetTrackpadInputStateForMonitoringRestart()
        restartTrackpadMonitoringIfNeeded(reason: "workspace wake")
    }

    private func handleMultitouchDeviceConfigurationChanged() {
        guard !isShuttingDown else {
            return
        }

        DebugLog.info(DebugLog.dock, "Multitouch device configuration changed; refreshing trackpad gesture monitoring")
        resetTrackpadInputStateForMonitoringRestart()
        restartTrackpadMonitoringIfNeeded(reason: "multitouch device change")
    }

    private func resetTrackpadInputStateForMonitoringRestart() {
        pendingTouchFrame = nil
        isProcessingTouchFrame = false
        lastTouchCount = 0
        suppressGesturesUntilTouchLift = false
        touchSequenceTracker.reset()
        dockProbe.clearCache()
        titleBarProbe.clearCache()
        resetGestureStateForNewTouchSequence(rebuildRecognizers: true)
    }

    private func syncMonitoring() {
        guard !isShuttingDown else {
            return
        }

        let state = MonitoringState(
            dockCornerDragEnabled: settingsStore.dockCornerDragSnapEnabled,
            titleBarCornerDragEnabled: settingsStore.titleBarCornerDragSnapEnabled,
            dockGesturesEnabled: settingsStore.dockGesturesEnabled,
            titleBarGesturesEnabled: settingsStore.titleBarGesturesEnabled,
            displayMoveActionsEnabled: settingsStore.experimentalDisplayMoveActionsEnabled
        )
        guard state != monitoringState else { return }

        monitoringState = state
        DebugLog.info(
            DebugLog.dock,
            "Syncing gesture monitoring; dockGesturesEnabled=\(state.dockGesturesEnabled), titleBarGesturesEnabled=\(state.titleBarGesturesEnabled), dockCornerDragEnabled=\(state.dockCornerDragEnabled), titleBarCornerDragEnabled=\(state.titleBarCornerDragEnabled), displayMoveActionsEnabled=\(state.displayMoveActionsEnabled)"
        )
        touchSequenceTracker.reset()
        lastTouchCount = 0
        suppressGesturesUntilTouchLift = false
        dockRecognizer = makeConfiguredRecognizer()
        dockCornerDragRecognizer = makeConfiguredCornerDragRecognizer()
        titleBarRecognizer = makeConfiguredRecognizer()
        titleBarCornerDragRecognizer = makeConfiguredCornerDragRecognizer()
        titleBarSessionHoverSource = nil
        activeCornerDragApplication = nil
        activeCornerDragSource = nil
        activeCornerDragAction = nil
        activeCornerDragAnchorPoint = nil
        activeCornerDragTouchOrigin = nil
        activeCornerDragTouchReferencePoint = nil
        endSmoothDockingSession(restore: true)
        clearDangerGestureConfirmation()
        dockProbe.clearCache()
        titleBarProbe.clearCache()
        pendingTouchFrame = nil
        isProcessingTouchFrame = false
        cancelPendingReleaseAction()

        applyTrackpadMonitoringState()

        syncGestureStateWatchdog()
    }

    func setSettingsWindowHoverSuppressed(_ isSuppressed: Bool) {
        guard !isShuttingDown else {
            return
        }

        guard settingsWindowHoverSuppressionRequested != isSuppressed else {
            return
        }

        settingsWindowHoverSuppressionRequested = isSuppressed

        if isSuppressed && !activeInteractionPreventsSettingsHoverPause {
            pendingTouchFrame = nil
            isProcessingTouchFrame = false
            lastTouchCount = 0
            suppressGesturesUntilTouchLift = false
            touchSequenceTracker.reset()
            dockProbe.clearCache()
            titleBarProbe.clearCache()
            resetGestureStateForNewTouchSequence()
        }

        applyTrackpadMonitoringState()
    }

    private var monitoringRequestedBySettings: Bool {
        guard let monitoringState else {
            return gestureTargetCaptureController.isCapturing
        }

        return monitoringState.dockGesturesEnabled ||
            monitoringState.titleBarGesturesEnabled ||
            gestureTargetCaptureController.isCapturing
    }

    private var activeInteractionPreventsSettingsHoverPause: Bool {
        hasActiveGestureState ||
            smoothDockingSession != nil ||
            finishingSmoothDockingSession != nil ||
            gestureTargetCaptureController.isCapturing
    }

    private var shouldSuppressTrackpadMonitoringForSettingsHover: Bool {
        settingsWindowHoverSuppressionRequested && !activeInteractionPreventsSettingsHoverPause
    }

    private var shouldMonitorTrackpad: Bool {
        monitoringRequestedBySettings && !shouldSuppressTrackpadMonitoringForSettingsHover
    }

    private func applyTrackpadMonitoringState() {
        if shouldMonitorTrackpad {
            guard !monitor.isMonitoringActive else {
                return
            }

            DebugLog.info(DebugLog.dock, "Starting trackpad gesture monitoring")
            monitor.startIfAvailable()
            return
        }

        guard monitor.isMonitoringActive else {
            return
        }

        if shouldSuppressTrackpadMonitoringForSettingsHover {
            DebugLog.info(
                DebugLog.dock,
                "Pausing trackpad gesture monitoring while pointer is inside settings window"
            )
        } else {
            DebugLog.info(DebugLog.dock, "Stopping trackpad gesture monitoring")
        }

        monitor.stop()
    }

    private func restartTrackpadMonitoringIfNeeded(reason: String) {
        guard shouldMonitorTrackpad else {
            return
        }

        DebugLog.info(DebugLog.dock, "Restarting trackpad gesture monitoring after \(reason)")
        monitor.stop()
        monitor.startIfAvailable()
        DebugLog.info(DebugLog.dock, "Trackpad gesture monitoring restart requested after \(reason)")
    }

    private func schedule(frame: TrackpadTouchFrame) {
        guard !isShuttingDown else { return }

        pendingTouchFrame = frame
        guard !isProcessingTouchFrame else { return }

        isProcessingTouchFrame = true
        drainPendingFrames()
    }

    private func drainPendingFrames() {
        defer {
            isProcessingTouchFrame = false
        }

        while let nextFrame = pendingTouchFrame {
            pendingTouchFrame = nil
            handle(frame: nextFrame)
        }
    }

    private func handle(frame: TrackpadTouchFrame) {
        guard !isShuttingDown else { return }
        defer {
            syncGestureStateWatchdog()
        }

        let dockGesturesEnabled = settingsStore.dockGesturesEnabled
        let titleBarGesturesEnabled = settingsStore.titleBarGesturesEnabled
        let dockCornerDragEnabled = dockGesturesEnabled && settingsStore.dockCornerDragSnapEnabled
        let titleBarCornerDragEnabled = titleBarGesturesEnabled && settingsStore.titleBarCornerDragSnapEnabled
        let targetCaptureEnabled = gestureTargetCaptureController.isCapturing
        guard dockGesturesEnabled || titleBarGesturesEnabled || targetCaptureEnabled else { return }

        let touchCount = frame.touches.count
        let previousTouchCount = lastTouchCount
        lastTouchCount = touchCount

        refreshRecognizerConfiguration()

        if targetCaptureEnabled {
            handleGestureTargetCapture(frame: frame)
            return
        }

        if suppressGesturesUntilTouchLift {
            if frame.touches.isEmpty {
                suppressGesturesUntilTouchLift = false
            }
            return
        }

        if frame.touches.count != 2 {
            standardGestureTriggeredInCurrentContact = false
        }

        guard dockGesturesEnabled || titleBarGesturesEnabled else { return }

        if case .restarted(let previousIdentifiers, let currentIdentifiers) = touchSequenceTracker.consume(frame) {
            if hasActiveGestureState {
                DebugLog.info(
                    DebugLog.dock,
                    "Detected fresh two-finger contact \(currentIdentifiers) replacing \(previousIdentifiers) without an intervening lift; resetting stale gesture state"
                )
                resetGestureStateForNewTouchSequence()
            }
        }

        if let interruption = gestureSessionTouchInterruption(
            touchCount: touchCount,
            previousTouchCount: previousTouchCount,
            hasPendingReleaseAction: releaseDeferredGestureState.hasAction,
            hasActiveCornerDrag: activeCornerDragApplication != nil
        ) {
            if dockCornerDragRecognizer.isActive || titleBarCornerDragRecognizer.isActive {
                if !releaseDeferredGestureState.hasAction {
                    endSmoothDockingSession(restore: true)
                }
                resetCornerDragSession(dismissFeedback: !releaseDeferredGestureState.hasAction)
            }
            if releaseDeferredGestureState.hasAction {
                switch interruption {
                case .release:
                    executePendingReleaseAction()
                case .invalidAdditionalTouch:
                    DebugLog.info(
                        DebugLog.dock,
                        "Detected \(touchCount)-finger interruption while waiting for a two-finger release; cancelling pending gesture state"
                    )
                    cancelPendingReleaseAction()
                }
            }
            // Still let recognizers see the zero-touch frame.
        }

        // Keep the hot path cheap: only two-finger input can produce these gestures.
        guard frame.touches.count == 2 else {
            if dockGesturesEnabled {
                _ = dockRecognizer.process(frame: frame, hoveredApplication: nil)
                _ = dockCornerDragRecognizer.process(frame: frame, hoveredApplication: nil)
            }
            if titleBarGesturesEnabled {
                _ = titleBarRecognizer.process(frame: frame, hoveredApplication: nil)
                titleBarSessionHoverSource = nil
                _ = titleBarCornerDragRecognizer.process(frame: frame, hoveredApplication: nil)
            }
            return
        }

        // Check for reverse swipe cancellation while fingers are still down.
        if releaseDeferredGestureState.hasGestureAnchor {
            checkReverseCancellation(frame: frame)
            return
        }

        let needsDockLookup = gestureHoverLookupRequired(
            gesturesEnabled: dockGesturesEnabled,
            standardRecognizerRequiresHoveredApplication: dockRecognizer.requiresHoveredApplication,
            cornerDragEnabled: dockCornerDragEnabled,
            cornerDragRecognizerRequiresHoveredApplication: dockCornerDragRecognizer.requiresHoveredApplication,
            hasActiveCornerDragApplication: activeCornerDragApplication != nil
        )
        let needsTitleBarLookup = gestureHoverLookupRequired(
            gesturesEnabled: titleBarGesturesEnabled,
            standardRecognizerRequiresHoveredApplication: titleBarRecognizer.requiresHoveredApplication,
            cornerDragEnabled: titleBarCornerDragEnabled,
            cornerDragRecognizerRequiresHoveredApplication: titleBarCornerDragRecognizer.requiresHoveredApplication,
            hasActiveCornerDragApplication: activeCornerDragApplication != nil
        )
        let mouseLocation = (needsDockLookup || needsTitleBarLookup) ? NSEvent.mouseLocation : nil
        let hoveredDockApplication = needsDockLookup ? mouseLocation.flatMap {
            dockProbe.hoveredTarget(
                at: $0,
                requireFrontmostOwnership: settingsStore.titleBarOverlayProtectionEnabled
            )
        } : nil
        let hoveredTitleBarTarget: TitleBarHoverTarget?
        if needsTitleBarLookup && hoveredDockApplication == nil, let mouseLocation {
        #if DEBUG
            if settingsStore.debugLoggingEnabled {
                let start = CFAbsoluteTimeGetCurrent()
                hoveredTitleBarTarget = titleBarProbe.hoveredTarget(
                    at: mouseLocation,
                    requireFrontmostOwnership: settingsStore.titleBarOverlayProtectionEnabled,
                    titleBarHeight: CGFloat(settingsStore.titleBarTriggerHeight),
                    allowFullScreen: settingsStore.smartPinchExitFullScreenEnabled,
                    allowBrowserTabFallback: settingsStore.smartBrowserTabCloseEnabled
                )
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                DebugLog.debug(
                    DebugLog.dock,
                    String(format: "titleBarProbe.hoveredTarget took %.1f ms", elapsedMs)
                )
            } else {
                hoveredTitleBarTarget = titleBarProbe.hoveredTarget(
                    at: mouseLocation,
                    requireFrontmostOwnership: settingsStore.titleBarOverlayProtectionEnabled,
                    titleBarHeight: CGFloat(settingsStore.titleBarTriggerHeight),
                    allowFullScreen: settingsStore.smartPinchExitFullScreenEnabled,
                    allowBrowserTabFallback: settingsStore.smartBrowserTabCloseEnabled
                )
            }
        #else
            hoveredTitleBarTarget = titleBarProbe.hoveredTarget(
                at: mouseLocation,
                requireFrontmostOwnership: settingsStore.titleBarOverlayProtectionEnabled,
                titleBarHeight: CGFloat(settingsStore.titleBarTriggerHeight),
                allowFullScreen: settingsStore.smartPinchExitFullScreenEnabled,
                allowBrowserTabFallback: settingsStore.smartBrowserTabCloseEnabled
            )
        #endif
        } else {
            hoveredTitleBarTarget = nil
        }

#if DEBUG
        if shouldLogFrame(
            touchCount: frame.touches.count,
            dockHoveredApplication: hoveredDockApplication,
            titleBarHoveredApplication: hoveredTitleBarTarget
        ) {
            let touchSummary = frame.touches
                .map { "#\($0.identifier)=\(NSStringFromPoint($0.position))" }
                .joined(separator: ", ")
            let mouseDescription = mouseLocation.map(NSStringFromPoint) ?? "<skipped>"
            DebugLog.debug(
                DebugLog.dock,
                "Received touch frame with \(frame.touches.count) touches at mouse \(mouseDescription); dock hover = \(hoveredDockApplication?.logDescription ?? "nil"); title-bar hover = \(hoveredTitleBarTarget?.logDescription ?? "nil"); state = \(gestureStateDebugDescription()); touches = [\(touchSummary)]"
            )
        }
#endif

        if dockCornerDragEnabled && !standardGestureTriggeredInCurrentContact {
            let dockCornerDragEvent = dockCornerDragRecognizer.process(
                frame: frame,
                hoveredApplication: hoveredDockApplication
            )
            if handleCornerDragEvent(
                dockCornerDragEvent,
                frame: frame,
                hoveredApplication: hoveredDockApplication,
                anchorPoint: mouseLocation ?? NSEvent.mouseLocation,
                source: .dock
            ) {
                return
            }
        }

        if titleBarCornerDragEnabled && !standardGestureTriggeredInCurrentContact {
            let cornerDragEvent = titleBarCornerDragRecognizer.process(
                frame: frame,
                hoveredApplication: hoveredTitleBarTarget?.source == .titleBar
                    ? hoveredTitleBarTarget?.application
                    : nil
            )
            if handleCornerDragEvent(
                cornerDragEvent,
                frame: frame,
                hoveredApplication: hoveredTitleBarTarget?.source == .titleBar
                    ? hoveredTitleBarTarget?.application
                    : nil,
                anchorPoint: mouseLocation ?? NSEvent.mouseLocation,
                source: .titleBar
            ) {
                return
            }
        }

        if dockGesturesEnabled, let dockEvent = dockRecognizer.process(frame: frame, hoveredApplication: hoveredDockApplication) {
            standardGestureTriggeredInCurrentContact = true
            dockCornerDragRecognizer.reset()
            titleBarCornerDragRecognizer.reset()
            titleBarRecognizer.reset()
            titleBarSessionHoverSource = nil
            let anchorPoint = mouseLocation ?? NSEvent.mouseLocation
            handleDockGestureEvent(dockEvent, anchorPoint: anchorPoint, touches: frame.touches)
            return
        }

        if titleBarRecognizer.requiresHoveredApplication {
            titleBarSessionHoverSource = hoveredTitleBarTarget?.source
        }

        guard titleBarGesturesEnabled, let titleBarEvent = titleBarRecognizer.process(frame: frame, hoveredApplication: hoveredTitleBarTarget?.application) else {
            return
        }

        standardGestureTriggeredInCurrentContact = true
        dockCornerDragRecognizer.reset()
        titleBarCornerDragRecognizer.reset()
        dockRecognizer.reset()
        let anchorPoint = mouseLocation ?? NSEvent.mouseLocation
        handleTitleBarGestureEvent(
            titleBarEvent,
            hoverSource: titleBarSessionHoverSource ?? hoveredTitleBarTarget?.source ?? .titleBar,
            anchorPoint: anchorPoint,
            touches: frame.touches
        )
    }

    private func handleGestureTargetCapture(frame: TrackpadTouchFrame) {
        guard frame.touches.count == 2 else {
            _ = gestureTargetCaptureRecognizer.process(frame: frame)
            return
        }

        guard let gesture = gestureTargetCaptureRecognizer.process(frame: frame) else {
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        if let appIdentity = capturedAppIdentity(at: mouseLocation) {
            showGestureTargetCaptureHUD(
                gesture: gesture,
                applicationName: appIdentity.localizedName,
                anchorPoint: mouseLocation
            )
            gestureTargetCaptureController.complete(with: GestureExcludedApplication(appIdentity))
            DebugLog.info(
                DebugLog.dock,
                "Captured gesture exclusion target \(appIdentity.logDescription) at \(NSStringFromPoint(mouseLocation))"
            )
        } else {
            gestureTargetCaptureController.miss()
            DebugLog.info(
                DebugLog.dock,
                "Gesture exclusion target capture missed at \(NSStringFromPoint(mouseLocation))"
            )
        }

        gestureTargetCaptureRecognizer.reset()
        suppressGesturesUntilTouchLift = monitor.isMonitoringActive
        // The capture success HUD uses the same presenter, so a full gesture reset here would hide it immediately.
    }

    private func capturedAppIdentity(at appKitPoint: CGPoint) -> AppIdentity? {
        if let dockTarget = dockProbe.hoveredTarget(at: appKitPoint, requireFrontmostOwnership: false) {
            return dockTarget.appIdentity
        }

        if let hitAppIdentity = appIdentityAtHitPoint(appKitPoint) {
            return hitAppIdentity
        }

        if let titleBarTarget = titleBarProbe.hoveredTarget(
            at: appKitPoint,
            requireFrontmostOwnership: false,
            titleBarHeight: CGFloat(settingsStore.titleBarTriggerHeight),
            allowFullScreen: true,
            allowBrowserTabFallback: false
        ) {
            return titleBarTarget.application.appIdentity
        }

        return nil
    }

    private func appIdentityAtHitPoint(_ appKitPoint: CGPoint) -> AppIdentity? {
        guard let processIdentifier = AXAttributeReader.processIdentifier(at: appKitPoint) else {
            return nil
        }

        if let appIdentity = registry.appIdentity(forProcessIdentifier: processIdentifier) {
            return appIdentity
        }

        guard let application = NSRunningApplication(processIdentifier: processIdentifier) else {
            return nil
        }

        return AppIdentity(application: application)
    }

    private func showGestureTargetCaptureHUD(
        gesture: DockGestureKind,
        applicationName: String,
        anchorPoint: CGPoint
    ) {
        gestureFeedbackPresenter.show(
            gesture: gesture,
            gestureTitle: settingsStore.localized("gesture.capture.selected.title"),
            actionTitle: String(
                format: settingsStore.localized("gesture.capture.selected.application_format"),
                applicationName
            ),
            anchor: anchorPoint,
            persistent: false,
            preview: nil
        )
        gestureFeedbackPresenter.scheduleDismiss()
    }

    private func handleCornerDragEvent(
        _ event: TitleBarCornerDragEvent?,
        frame: TrackpadTouchFrame,
        hoveredApplication: InteractionTarget?,
        anchorPoint: CGPoint,
        source: CornerDragSource
    ) -> Bool {
        switch event {
        case .began(let application, let startAveragePoint, let currentAveragePoint):
            let surface: GestureExclusionSurface = source == .dock ? .dock : .titleBar
            guard !settingsStore.isCornerDragExcluded(on: surface, for: application) else {
                resetCornerDragRecognizer(for: source)
                DebugLog.debug(
                    DebugLog.dock,
                    "Ignoring excluded \(source.logLabel) corner drag for \(application.logDescription)"
                )
                return false
            }

            guard !standardGestureWouldTrigger(
                beforeCornerDragFrom: source,
                frame: frame,
                hoveredApplication: hoveredApplication ?? application
            ) else {
                resetCornerDragRecognizer(for: source)
                DebugLog.debug(
                    DebugLog.dock,
                    "Suppressed \(source.logLabel) corner drag entry because a standard gesture matched first"
                )
                return false
            }
            if source == .dock {
                dockRecognizer.reset()
            } else {
                titleBarRecognizer.reset()
                titleBarSessionHoverSource = nil
            }
            releaseDeferredGestureState.clear()
            clearDangerGestureConfirmation()
            endSmoothDockingSession(restore: false)
            gestureFeedbackPresenter.dismiss()
            activeCornerDragApplication = application
            activeCornerDragSource = source
            activeCornerDragAction = nil
            activeCornerDragAnchorPoint = anchorPoint
            activeCornerDragTouchOrigin = startAveragePoint
            activeCornerDragTouchReferencePoint = startAveragePoint
            installEscMonitor()
            updateCornerDragFeedback(
                currentTouchPoint: currentAveragePoint,
                forcePresentation: true
            )
            DebugLog.info(DebugLog.dock, "Entered \(source.logLabel) corner drag mode for \(application.logDescription)")
            return true
        case .changed(let application, _, let currentAveragePoint):
            let surface: GestureExclusionSurface = source == .dock ? .dock : .titleBar
            guard !settingsStore.isCornerDragExcluded(on: surface, for: application) else {
                releaseDeferredGestureState.clear()
                endSmoothDockingSession(restore: true)
                resetCornerDragSession(dismissFeedback: true)
                DebugLog.debug(
                    DebugLog.dock,
                    "Cancelled excluded \(source.logLabel) corner drag for \(application.logDescription)"
                )
                return true
            }
            updateCornerDragFeedback(currentTouchPoint: currentAveragePoint)
            return true
        case .ended:
            return activeCornerDragApplication != nil
        case .none:
            let recognizerIsActive = source == .dock
                ? dockCornerDragRecognizer.isActive
                : titleBarCornerDragRecognizer.isActive
            guard recognizerIsActive else {
                return false
            }
            return hoveredApplication != nil || activeCornerDragApplication != nil
        }
    }

    private func handleDockGestureEvent(_ event: DockGestureEvent, anchorPoint: CGPoint, touches: [TrackpadTouchSample]) {
        let application = event.application

        if let pending = pendingDangerGestureConfirmation,
           case .dock(let pendingAction, let pendingApp) = pending.source,
           dockDangerGestureConfirmationMatches(
               pendingConfirmationGesture: pending.confirmationGesture,
               pendingApplication: pendingApp,
               confirmationGesture: event.gesture,
               application: application
        ) {
            guard settingsStore.dockGestureIsEnabled(for: event.gesture) else {
                clearDangerGestureConfirmation()
                DebugLog.debug(DebugLog.dock, "Ignoring disabled Dock confirmation gesture \(event.gesture.rawValue)")
                return
            }
            guard settingsStore.isDockGestureActionAvailable(pendingAction) else {
                clearDangerGestureConfirmation()
                DebugLog.debug(DebugLog.dock, "Ignoring unavailable Dock confirmation action \(pendingAction.rawValue)")
                return
            }
            guard !settingsStore.isGestureExcluded(event.gesture, on: .dock, for: application) else {
                clearDangerGestureConfirmation()
                DebugLog.debug(
                    DebugLog.dock,
                    "Ignoring excluded Dock confirmation gesture \(event.gesture.rawValue) for \(application.logDescription)"
                )
                return
            }

            clearDangerGestureConfirmation()
            DebugLog.info(DebugLog.dock, "Danger gesture confirmation accepted for dock action \(pendingAction.rawValue)")
            scheduleDockGestureAction(pendingAction, for: pendingApp, gesture: pending.triggerGesture)
            return
        }

        guard settingsStore.dockGestureIsEnabled(for: event.gesture) else {
            DebugLog.debug(DebugLog.dock, "Ignoring disabled Dock gesture \(event.gesture.rawValue)")
            return
        }
        guard !settingsStore.isGestureExcluded(event.gesture, on: .dock, for: event.application) else {
            clearDangerGestureConfirmation()
            DebugLog.debug(
                DebugLog.dock,
                "Ignoring excluded Dock gesture \(event.gesture.rawValue) for \(event.application.logDescription)"
            )
            return
        }
        let action = settingsStore.dockGestureAction(for: event.gesture)
        guard settingsStore.isDockGestureActionAvailable(action) else {
            DebugLog.debug(DebugLog.dock, "Ignoring unavailable Dock gesture action \(action.rawValue)")
            return
        }

        if requiresDangerGestureConfirmation(dockGesture: event.gesture, dockAction: action) {
            showDangerGestureConfirmation(
                gesture: event.gesture,
                actionTitle: action.title(preferredLanguages: settingsStore.preferredLanguages),
                anchorPoint: anchorPoint,
                source: .dock(action: action, application: application)
            )
            return
        }

        clearDangerGestureConfirmation(dismissFeedback: false)

        let persistent = settingsStore.executeGestureOnRelease
        gestureFeedbackPresenter.show(
            gesture: event.gesture,
            gestureTitle: event.gesture.title(preferredLanguages: settingsStore.preferredLanguages),
            actionTitle: action.title(preferredLanguages: settingsStore.preferredLanguages),
            anchor: anchorPoint,
            persistent: persistent,
            preview: nil
        )
        DebugLog.info(
            DebugLog.dock,
            "Dock gesture \(event.gesture.rawValue) mapped to \(action.rawValue) for \(application.logDescription)"
        )

        if persistent {
            releaseDeferredGestureState.stageDockAction(
                action,
                application: application,
                gesture: event.gesture,
                touches: touches
            )
            installEscMonitor()
            DebugLog.info(DebugLog.dock, "Deferred dock action \(action.rawValue) until finger release")
        } else {
            scheduleDockGestureAction(action, for: application, gesture: event.gesture)
        }
    }

    private func scheduleDockGestureAction(
        _ action: DockGestureAction,
        for application: InteractionTarget,
        gesture: DockGestureKind
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isShuttingDown else { return }

            await Task.yield()
            guard !self.isShuttingDown else { return }
            guard !self.settingsStore.isGestureExcluded(gesture, on: .dock, for: application) else {
                DebugLog.info(DebugLog.dock, "Ignoring deferred excluded Dock gesture \(gesture.rawValue)")
                return
            }
            guard self.settingsStore.isDockGestureActionAvailable(action) else {
                DebugLog.info(DebugLog.dock, "Ignoring unavailable Dock gesture action \(action.rawValue)")
                return
            }

            // Give AppKit one frame to present HUD before heavier restore AX work.
            if action == .restoreWindow {
                try? await Task.sleep(nanoseconds: self.restoreHUDLeadDelay)
                guard !self.isShuttingDown else { return }
            }

            self.performDockGestureAction(action, for: application)
        }
    }

    private func performDockGestureAction(_ action: DockGestureAction, for application: InteractionTarget) {
        guard settingsStore.isDockGestureActionAvailable(action) else {
            DebugLog.info(DebugLog.dock, "Ignoring unavailable Dock gesture action \(action.rawValue)")
            return
        }

        runAsyncWindowAction(failureMessage: "Dock gesture action failed") { [self] in
            switch action {
            case .minimizeWindow:
                let result = try windowManager.minimizeVisibleWindowWithResult(of: application)
                recordDockRestoreHandoffIfNeeded(result, for: application)
                try requireWindowActionPerformed(
                    result.performed
                )
            case .restoreWindow:
                switch application {
                case .window(let windowIdentity, _, let source) where source.isDockMinimizedItem:
                    try requireWindowActionPerformed(
                        try windowManager.restoreWindow(windowIdentity)
                    )
                case .unresolvedDockMinimizedItem(let handle):
                    try requireWindowActionPerformed(
                        try windowManager.restoreDockItem(handle)
                    )
                case .application(let appIdentity, _), .window(_, let appIdentity, _):
                    try requireWindowActionPerformed(
                        try restoreMinimizedWindowUsingHandoffIfAvailable(
                            appIdentity,
                            target: application
                        )
                    )
                }
            case .cycleWindowsForward:
                try requireWindowActionPerformed(
                    try windowManager.cycleVisibleWindows(of: application, direction: .forward)
                )
            case .cycleWindowsBackward:
                try requireWindowActionPerformed(
                    try windowManager.cycleVisibleWindows(of: application, direction: .backward)
                )
            case .closeWindow:
                try requireWindowActionPerformed(
                    try windowManager.closeWindow(of: application, preferredAppKitPoint: nil)
                )
            case .closeTab:
                guard BrowserTabProbe.simulateMiddleClickAtMouseLocation() else {
                    throw WindowManagerError.unableToPerformAction
                }
            case .quitApplication:
                guard let appIdentity = application.appIdentity else {
                    throw WindowManagerError.unableToPerformAction
                }
                try requireWindowActionPerformed(
                    try windowManager.quitApplication(matching: appIdentity)
                )
            case .toggleFullScreenWindow:
                try requireWindowActionPerformed(
                    try windowManager.toggleFullScreenWindow(of: application)
                )
            case .exitFullScreenWindow:
                try requireWindowActionPerformed(
                    try windowManager.exitFullScreenWindow(of: application)
                )
            case .moveWindowToNextDisplay:
                try await windowManager.perform(
                    .moveToNextDisplay,
                    on: application,
                    layoutEngine: layoutEngine,
                    preferredAppKitPoint: nil
                )
            case .moveWindowToPreviousDisplay:
                try await windowManager.perform(
                    .moveToPreviousDisplay,
                    on: application,
                    layoutEngine: layoutEngine,
                    preferredAppKitPoint: nil
                )
            }
        }
    }

    private func recordDockRestoreHandoffIfNeeded(
        _ result: MinimizeVisibleWindowResult,
        for target: InteractionTarget
    ) {
        guard
            result.performed,
            target.source?.isDockAppItem == true,
            let reference = result.reference
        else {
            return
        }

        dockRestoreHandoffRouter.record(reference)
        DebugLog.debug(
            DebugLog.dock,
            "Recorded Dock restore handoff for \(reference.appIdentity.logDescription)"
        )
    }

    private func restoreMinimizedWindowUsingHandoffIfAvailable(
        _ appIdentity: AppIdentity,
        target: InteractionTarget
    ) throws -> Bool {
        if let windowIdentity = dockRestoreHandoffRouter.consumeRestoreWindow(for: target) {
            do {
                let performed = try windowManager.restoreWindow(windowIdentity)
                if performed {
                    DebugLog.debug(
                        DebugLog.dock,
                        "Restored Dock handoff window for \(appIdentity.logDescription)"
                    )
                    return true
                }

                DebugLog.debug(
                    DebugLog.dock,
                    "Dock handoff restore returned false for \(appIdentity.logDescription); falling back to app restore"
                )
            } catch {
                DebugLog.debug(
                    DebugLog.dock,
                    "Dock handoff restore failed for \(appIdentity.logDescription): \(error.localizedDescription); falling back to app restore"
                )
            }
        }

        return try windowManager.restoreMinimizedWindow(of: appIdentity)
    }

    private func handleTitleBarGestureEvent(
        _ event: DockGestureEvent,
        hoverSource: TitleBarHoverSource,
        anchorPoint: CGPoint,
        touches: [TrackpadTouchSample]
    ) {
        guard let action = titleBarAction(for: event.gesture) else {
            DebugLog.debug(DebugLog.dock, "Ignoring unsupported title-bar gesture \(event.gesture.rawValue)")
            return
        }

        if let pending = pendingDangerGestureConfirmation,
           case .titleBar(let pendingAction, let pendingEvent, let pendingAnchorPoint, let pendingReplaces) = pending.source,
           titleBarDangerGestureConfirmationMatches(
               pendingConfirmationGesture: pending.confirmationGesture,
               pendingApplication: pendingEvent.application,
               confirmationGesture: event.gesture,
               application: event.application
        ) {
            guard settingsStore.titleBarGestureIsEnabled(for: event.gesture) else {
                clearDangerGestureConfirmation()
                DebugLog.debug(DebugLog.dock, "Ignoring disabled title-bar confirmation gesture \(event.gesture.rawValue)")
                return
            }
            guard !settingsStore.isGestureExcluded(event.gesture, on: .titleBar, for: event.application) else {
                clearDangerGestureConfirmation()
                DebugLog.debug(
                    DebugLog.dock,
                    "Ignoring excluded title-bar confirmation gesture \(event.gesture.rawValue) for \(event.application.logDescription)"
                )
                return
            }
            guard hoverSource.allowsGestureAction(pendingAction) else {
                clearDangerGestureConfirmation()
                DebugLog.debug(
                    DebugLog.dock,
                    "Ignoring title-bar confirmation gesture \(event.gesture.rawValue) from hover source because \(String(describing: pendingAction)) is not allowed"
                )
                return
            }
            let confirmationFullScreenWindow = try? windowManager.preferredFullScreenWindow(
                matching: event.application,
                preferredAppKitPoint: anchorPoint
            )
            if confirmationFullScreenWindow != nil,
               !(settingsStore.smartPinchExitFullScreenEnabled && event.gesture == .pinchIn) {
                clearDangerGestureConfirmation()
                DebugLog.debug(
                    DebugLog.dock,
                    "Ignoring title-bar confirmation gesture \(event.gesture.rawValue) in Full Screen because it is not Pinch In"
                )
                return
            }

            clearDangerGestureConfirmation()
            DebugLog.info(DebugLog.dock, "Danger gesture confirmation accepted for title-bar action \(String(describing: pendingAction))")
            executeTitleBarAction(
                pendingAction,
                event: pendingEvent,
                anchorPoint: pendingAnchorPoint,
                replacesWithTabClose: pendingReplaces
            )
            return
        }

        guard settingsStore.titleBarGestureIsEnabled(for: event.gesture) else {
            DebugLog.debug(DebugLog.dock, "Ignoring disabled title-bar gesture \(event.gesture.rawValue)")
            return
        }

        guard !settingsStore.isGestureExcluded(event.gesture, on: .titleBar, for: event.application) else {
            clearDangerGestureConfirmation()
            DebugLog.debug(
                DebugLog.dock,
                "Ignoring excluded title-bar gesture \(event.gesture.rawValue) for \(event.application.logDescription)"
            )
            return
        }

        guard hoverSource.allowsGestureAction(action) else {
            DebugLog.debug(
                DebugLog.dock,
                "Ignoring title-bar gesture \(event.gesture.rawValue) from browser-tab fallback because \(String(describing: action)) is not close/quit"
            )
            return
        }

        let fullScreenWindow = try? windowManager.preferredFullScreenWindow(
            matching: event.application,
            preferredAppKitPoint: anchorPoint
        )
        let isInFullScreen = fullScreenWindow != nil
        let replacesWithFullScreenExit = titleBarGestureReplacesWithFullScreenExit(
            gesture: event.gesture,
            isInFullScreen: isInFullScreen
        )

        // Whitelist: In Full Screen, ONLY Pinch In is allowed (for smart exit).
        if isInFullScreen {
            guard settingsStore.smartPinchExitFullScreenEnabled, event.gesture == .pinchIn else {
                DebugLog.debug(DebugLog.dock, "Ignoring title-bar gesture \(event.gesture.rawValue) in Full Screen because it is not Pinch In")
                return
            }
        } else if !settingsStore.isWindowActionAvailable(action) {
            DebugLog.debug(DebugLog.dock, "Ignoring unavailable title-bar window action \(String(describing: action))")
            return
        }

        let replacesWithTabClose = shouldReplaceWithBrowserTabClose(
            action: action,
            event: event,
            hoverSource: hoverSource,
            anchorPoint: anchorPoint,
            isInFullScreen: isInFullScreen
        )

        if !replacesWithTabClose,
           requiresDangerGestureConfirmation(
               titleBarGesture: event.gesture,
               action: action,
               application: event.application,
               isReplacedBySmartFullScreenExit: replacesWithFullScreenExit
           ) {
            showDangerGestureConfirmation(
                gesture: event.gesture,
                actionTitle: action.title(preferredLanguages: settingsStore.preferredLanguages),
                anchorPoint: anchorPoint,
                source: .titleBar(
                    action: action,
                    event: event,
                    anchorPoint: anchorPoint,
                    replacesWithTabClose: replacesWithTabClose
                )
            )
            return
        }

        clearDangerGestureConfirmation(dismissFeedback: false)

        var actionTitle = action.title(preferredLanguages: settingsStore.preferredLanguages)
        if replacesWithTabClose {
            actionTitle = L10n.string(
                "action.close_tab",
                preferredLanguages: settingsStore.preferredLanguages
            )
        } else if replacesWithFullScreenExit {
            actionTitle = L10n.string(
                "action.exit_full_screen",
                preferredLanguages: settingsStore.preferredLanguages
            )
        }

        let persistent = settingsStore.executeGestureOnRelease
        gestureFeedbackPresenter.show(
            gesture: event.gesture,
            gestureTitle: event.gesture.title(preferredLanguages: settingsStore.preferredLanguages),
            actionTitle: actionTitle,
            anchor: anchorPoint,
            persistent: persistent,
            preview: nil
        )
        DebugLog.info(
            DebugLog.dock,
            "Title-bar gesture \(event.gesture.rawValue) mapped to \(actionTitle) for \(event.application.logDescription)"
        )

        if persistent {
            releaseDeferredGestureState.stageTitleBarAction(
                action,
                event: event,
                anchorPoint: anchorPoint,
                replacesWithTabClose: replacesWithTabClose,
                touches: touches
            )
            if action.supportsSmoothDocking {
                startOrUpdateSmoothDockingSession(
                    for: action,
                    application: event.application,
                    anchorPoint: anchorPoint
                )
            } else {
                endSmoothDockingSession(restore: true)
            }
            installEscMonitor()
            DebugLog.info(DebugLog.dock, "Deferred title-bar action \(String(describing: action)) until finger release")
        } else {
            endSmoothDockingSession(restore: true)
            executeTitleBarAction(
                action,
                event: event,
                anchorPoint: anchorPoint,
                replacesWithTabClose: replacesWithTabClose
            )
        }
    }

    private func executeTitleBarAction(
        _ action: WindowAction,
        event: DockGestureEvent,
        anchorPoint: CGPoint,
        replacesWithTabClose: Bool = false
    ) {
        guard !settingsStore.isGestureExcluded(event.gesture, on: .titleBar, for: event.application) else {
            DebugLog.info(DebugLog.dock, "Ignoring excluded title-bar gesture \(event.gesture.rawValue)")
            return
        }

        runAsyncWindowAction(failureMessage: "Title-bar gesture action failed") { [self] in
            if replacesWithTabClose {
                if BrowserTabProbe.simulateMiddleClick(at: anchorPoint) {
                    DebugLog.info(
                        DebugLog.dock,
                        "Smart browser tab close replaced \(String(describing: action)) for \(event.application.logDescription)"
                    )
                    return
                }

                DebugLog.error(
                    DebugLog.dock,
                    "Smart browser tab close simulation failed; aborting instead of falling back to \(String(describing: action)) for \(event.application.logDescription)"
                )
                return
            }

            if settingsStore.smartPinchExitFullScreenEnabled, event.gesture == .pinchIn,
               let window = try windowManager.preferredFullScreenWindow(
                    matching: event.application,
                    preferredAppKitPoint: anchorPoint
               )
            {
                try windowManager.setFullScreen(false, for: window)
                DebugLog.info(DebugLog.dock, "Smart intercept: pinched in on full screen window, forced exit.")
                return
            }

            guard settingsStore.isWindowActionAvailable(action) else {
                DebugLog.info(DebugLog.dock, "Ignoring unavailable title-bar gesture action \(String(describing: action))")
                return
            }

            try await windowManager.perform(
                action,
                on: event.application,
                layoutEngine: layoutEngine,
                preferredAppKitPoint: anchorPoint
            )
        }
    }

    private func titleBarAction(for gesture: DockGestureKind) -> WindowAction? {
        settingsStore.titleBarGestureAction(for: gesture)
    }

    private func titleBarGestureReplacesWithFullScreenExit(
        gesture: DockGestureKind,
        isInFullScreen: Bool
    ) -> Bool {
        settingsStore.smartPinchExitFullScreenEnabled && isInFullScreen && gesture == .pinchIn
    }

    private func updateCornerDragFeedback(
        currentTouchPoint: CGPoint,
        forcePresentation: Bool = false
    ) {
        guard
            let application = activeCornerDragApplication,
            let source = activeCornerDragSource,
            let anchorPoint = activeCornerDragAnchorPoint,
            let touchOrigin = activeCornerDragTouchReferencePoint ?? activeCornerDragTouchOrigin
        else {
            return
        }

        let translation = CGPoint(
            x: currentTouchPoint.x - touchOrigin.x,
            y: currentTouchPoint.y - touchOrigin.y
        )
        let previousAction = activeCornerDragAction
        let nextAction: WindowAction?

        if let previousAction {
            nextAction = cornerDragTransitionAction(
                from: previousAction,
                forTouchTranslation: translation,
                threshold: cornerDragTranslationThreshold
            )
        } else {
            nextAction = cornerDragAction(
                forTouchTranslation: translation,
                threshold: cornerDragTranslationThreshold
            )
        }

        activeCornerDragAction = nextAction

        if let nextAction, nextAction != previousAction {
            activeCornerDragTouchReferencePoint = currentTouchPoint
        } else if previousAction == nil, nextAction == nil {
            activeCornerDragTouchReferencePoint = activeCornerDragTouchOrigin
        }

        if let nextAction {
            releaseDeferredGestureState.stageCornerDragAction(
                nextAction,
                application: application,
                anchorPoint: anchorPoint,
                source: source
            )
        } else {
            releaseDeferredGestureState.clearCornerDragAction()
        }

        guard forcePresentation || nextAction != previousAction else {
            return
        }

        let actionTitle = nextAction?.title(preferredLanguages: settingsStore.preferredLanguages)
            ?? settingsStore.localized("gesture.corner_drag.waiting")

        DebugLog.debug(
            DebugLog.dock,
            "Corner drag translation \(NSStringFromPoint(translation)) mapped to \(String(describing: nextAction)) for \(application.logDescription)"
        )

        gestureFeedbackPresenter.show(
            glyph: cornerDragGlyph(for: nextAction),
            gestureTitle: settingsStore.localized("gesture.corner_drag.title"),
            actionTitle: actionTitle,
            anchor: anchorPoint,
            persistent: true,
            preview: nil
        )

        if let nextAction {
            startOrUpdateSmoothDockingSession(
                for: nextAction,
                application: application,
                anchorPoint: anchorPoint
            )
        } else {
            restoreSmoothDockingSessionIfNeeded()
        }
    }

    private func resetCornerDragSession(
        dismissFeedback: Bool,
        rebuildRecognizers: Bool = false
    ) {
        if rebuildRecognizers {
            DebugLog.info(DebugLog.dock, "Rebuilding corner drag recognizers for stale gesture recovery")
            dockCornerDragRecognizer = makeConfiguredCornerDragRecognizer()
            titleBarCornerDragRecognizer = makeConfiguredCornerDragRecognizer()
        } else {
            dockCornerDragRecognizer.reset()
            titleBarCornerDragRecognizer.reset()
        }
        activeCornerDragApplication = nil
        activeCornerDragSource = nil
        activeCornerDragAction = nil
        activeCornerDragAnchorPoint = nil
        activeCornerDragTouchOrigin = nil
        activeCornerDragTouchReferencePoint = nil
        if dismissFeedback {
            gestureFeedbackPresenter.dismiss()
            syncEscMonitor()
        }
    }

    private var hasActiveGestureState: Bool {
        releaseDeferredGestureState.hasAction ||
            releaseDeferredGestureState.hasGestureAnchor ||
            !dockRecognizer.requiresHoveredApplication ||
            !titleBarRecognizer.requiresHoveredApplication ||
            activeCornerDragApplication != nil ||
            dockCornerDragRecognizer.isActive ||
            titleBarCornerDragRecognizer.isActive ||
            smoothDockingSession != nil
    }

    private func resetStandardRecognizers(rebuildRecognizers: Bool = false) {
        if rebuildRecognizers {
            DebugLog.info(DebugLog.dock, "Rebuilding standard gesture recognizers for stale gesture recovery")
            dockRecognizer = makeConfiguredRecognizer()
            titleBarRecognizer = makeConfiguredRecognizer()
        } else {
            dockRecognizer.reset()
            titleBarRecognizer.reset()
        }
        titleBarSessionHoverSource = nil
    }

    private func resetCornerDragRecognizer(for source: CornerDragSource) {
        switch source {
        case .dock:
            dockCornerDragRecognizer.reset()
        case .titleBar:
            titleBarCornerDragRecognizer.reset()
        }
    }

    private func standardGestureWouldTrigger(
        beforeCornerDragFrom source: CornerDragSource,
        frame: TrackpadTouchFrame,
        hoveredApplication: InteractionTarget?
    ) -> Bool {
        switch source {
        case .dock:
            return dockRecognizer.predictedEvent(
                frame: frame,
                hoveredApplication: hoveredApplication
            ) != nil
        case .titleBar:
            return titleBarRecognizer.predictedEvent(
                frame: frame,
                hoveredApplication: hoveredApplication
            ) != nil
        }
    }

    private func resetGestureStateForNewTouchSequence(rebuildRecognizers: Bool = false) {
        if rebuildRecognizers {
            DebugLog.info(DebugLog.dock, "Resetting gesture state by rebuilding recognizers for watchdog recovery")
        }
        clearDangerGestureConfirmation()
        releaseDeferredGestureState.clear()
        standardGestureTriggeredInCurrentContact = false
        resetStandardRecognizers(rebuildRecognizers: rebuildRecognizers)
        endSmoothDockingSession(restore: true)
        resetCornerDragSession(
            dismissFeedback: false,
            rebuildRecognizers: rebuildRecognizers
        )
        syncEscMonitor()
        gestureFeedbackPresenter.dismiss()
        syncGestureStateWatchdog()
    }

    private func gestureStateSnapshot() -> GestureStateSnapshot? {
        guard hasActiveGestureState else {
            return nil
        }

        let pendingActionKind: GestureStateSnapshot.PendingActionKind?
        switch releaseDeferredGestureState.actionKind {
        case .dock:
            pendingActionKind = .dock
        case .titleBar:
            pendingActionKind = .titleBar
        case .cornerDrag:
            pendingActionKind = .cornerDrag
        case .none:
            pendingActionKind = nil
        }

        return GestureStateSnapshot(
            pendingActionKind: pendingActionKind,
            pendingGestureKind: releaseDeferredGestureState.gestureKind,
            dockRecognizerCaptured: !dockRecognizer.requiresHoveredApplication,
            titleBarRecognizerCaptured: !titleBarRecognizer.requiresHoveredApplication,
            dockCornerDragActive: dockCornerDragRecognizer.isActive,
            titleBarCornerDragActive: titleBarCornerDragRecognizer.isActive,
            activeCornerDragProcessIdentifier: activeCornerDragApplication?.processIdentifier,
            activeCornerDragAction: activeCornerDragAction
        )
    }

    private func syncGestureStateWatchdog() {
        let nextState = gestureStateSnapshot()
        applyTrackpadMonitoringState()
        guard nextState != gestureStateWatchdogState else {
            return
        }

        invalidateGestureStateWatchdog()
        gestureStateWatchdogState = nextState

        guard let nextState else {
            DebugLog.debug(DebugLog.dock, "Disarming gesture state watchdog; no active gesture state remains")
            return
        }

        DebugLog.debug(DebugLog.dock, "Arming gesture state watchdog for active gesture state")
        let timer = Timer.scheduledTimer(withTimeInterval: gestureStateTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleGestureStateWatchdogFired(expectedState: nextState)
            }
        }
        timer.tolerance = min(1, gestureStateTimeout * 0.1)
        gestureStateWatchdog = timer
    }

    private func invalidateGestureStateWatchdog() {
        gestureStateWatchdog?.invalidate()
        gestureStateWatchdog = nil
    }

    private func handleGestureStateWatchdogFired(expectedState: GestureStateSnapshot) {
        guard !isShuttingDown else { return }
        guard gestureStateWatchdogState == expectedState else { return }

        #if DEBUG
        let stateDescription = gestureStateDebugDescription()
        #else
        let stateDescription = "watchdog_active"
        #endif
        DebugLog.error(
            DebugLog.dock,
            "Gesture state watchdog reset stale gesture state after \(Int(gestureStateTimeout))s; state = \(stateDescription)"
        )
        DebugLog.info(DebugLog.dock, "Clearing pending touch frame and rebuilding recognizers after watchdog timeout")
        pendingTouchFrame = nil
        isProcessingTouchFrame = false
        lastTouchCount = 0
        suppressGesturesUntilTouchLift = false
        touchSequenceTracker.reset()
        dockProbe.clearCache()
        titleBarProbe.clearCache()
        resetGestureStateForNewTouchSequence(rebuildRecognizers: true)
        restartTrackpadMonitoringIfNeeded(reason: "watchdog recovery")
    }

    private func cornerDragGlyph(for action: WindowAction?) -> GestureHUDGlyph {
        switch action {
        case .topLeftQuarter:
            return .diagonal(.topLeft)
        case .topRightQuarter:
            return .diagonal(.topRight)
        case .bottomLeftQuarter:
            return .diagonal(.bottomLeft)
        case .bottomRightQuarter:
            return .diagonal(.bottomRight)
        default:
            return .cornerMode
        }
    }

    private func shouldReplaceWithBrowserTabClose(
        action: WindowAction,
        event: DockGestureEvent,
        hoverSource: TitleBarHoverSource,
        anchorPoint: CGPoint,
        isInFullScreen: Bool
    ) -> Bool {
        guard settingsStore.smartBrowserTabCloseEnabled else {
            DebugLog.debug(DebugLog.dock, "Smart browser tab close disabled; skip replacement")
            return false
        }

        guard action.supportsBrowserTabCloseReplacement else {
            DebugLog.debug(DebugLog.dock, "Smart browser tab close skipped for non-close action \(String(describing: action))")
            return false
        }

        if hoverSource == .browserTabFallback {
            DebugLog.debug(DebugLog.dock, "Smart browser tab close accepted from browser-tab fallback")
            return true
        }

        guard let processIdentifier = event.application.processIdentifier else {
            return false
        }

        let isBrowserTab = BrowserTabProbe.isBrowserTab(
            at: anchorPoint,
            processIdentifier: processIdentifier
        )

        DebugLog.debug(
            DebugLog.dock,
            "Smart browser tab probe for \(event.application.logDescription) at \(NSStringFromPoint(anchorPoint)) => \(isBrowserTab)"
        )

        if isInFullScreen && !isBrowserTab {
            DebugLog.debug(DebugLog.dock, "Smart browser tab close skipped in full screen outside browser tab")
        }

        return isBrowserTab
    }

    // MARK: - Execute on Release

    private func handleEscapeKey() -> Bool {
        if gestureTargetCaptureController.isCapturing {
            cancelGestureTargetCapture()
            return true
        }
        if pendingDangerGestureConfirmation != nil {
            clearDangerGestureConfirmation(dismissFeedback: true)
            return true
        }
        if releaseDeferredGestureState.hasAction || activeCornerDragApplication != nil || smoothDockingSession != nil {
            cancelPendingReleaseAction()
            return true
        }
        return false
    }

    private var shouldMonitorEscKey: Bool {
        gestureTargetCaptureController.isCapturing ||
            pendingDangerGestureConfirmation != nil ||
            releaseDeferredGestureState.hasAction ||
            activeCornerDragApplication != nil ||
            smoothDockingSession != nil
    }

    private func syncEscMonitor() {
        if shouldMonitorEscKey {
            installEscMonitor()
        } else {
            removeEscMonitor()
        }
    }

    private func installEscMonitor() {
        guard globalEscMonitor == nil, localEscMonitor == nil else { return }
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return } // 53 = Esc
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = self?.handleEscapeKey()
                }
            } else {
                Task { @MainActor [weak self] in
                    _ = self?.handleEscapeKey()
                }
            }
        }
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event } // 53 = Esc
            let handled = MainActor.assumeIsolated {
                self?.handleEscapeKey() ?? false
            }
            return handled ? nil : event
        }
        DebugLog.debug(DebugLog.dock, "Installed Esc monitors for pending gesture")
    }

    private func removeEscMonitor() {
        let didRemoveMonitor = globalEscMonitor != nil || localEscMonitor != nil
        if let globalEscMonitor {
            NSEvent.removeMonitor(globalEscMonitor)
            self.globalEscMonitor = nil
        }
        if let localEscMonitor {
            NSEvent.removeMonitor(localEscMonitor)
            self.localEscMonitor = nil
        }
        if didRemoveMonitor {
            DebugLog.debug(DebugLog.dock, "Removed Esc monitors")
        }
    }

    // Deprecated: cancellation here only exists for the legacy preview-mode
    // flow that can still back out before finger release.
    private func cancelPendingReleaseAction() {
        guard releaseDeferredGestureState.hasAction || activeCornerDragApplication != nil else {
            endSmoothDockingSession(restore: true)
            syncEscMonitor()
            return
        }
        DebugLog.info(DebugLog.dock, "Cancelled pending gesture action")
        resetGestureStateForNewTouchSequence()
    }

    // MARK: - Danger Gesture Confirmation

    private func requiresDangerGestureConfirmation(
        titleBarGesture gesture: DockGestureKind,
        action: WindowAction,
        application: InteractionTarget,
        isReplacedBySmartFullScreenExit: Bool
    ) -> Bool {
        CloseGestureConfirmationPolicy.requiresConfirmationForTitleBarGesture(
            gesture: gesture,
            action: action,
            application: application,
            requiresDangerConfirmation: settingsStore.dangerGestureConfirmationEnabled
                && settingsStore.requiresDangerGestureConfirmation(gesture, on: .titleBar),
            isReplacedBySmartFullScreenExit: isReplacedBySmartFullScreenExit
        )
    }

    private func requiresDangerGestureConfirmation(
        dockGesture gesture: DockGestureKind,
        dockAction: DockGestureAction
    ) -> Bool {
        CloseGestureConfirmationPolicy.requiresConfirmationForDockGesture(
            gesture: gesture,
            action: dockAction,
            requiresDangerConfirmation: settingsStore.dangerGestureConfirmationEnabled
                && settingsStore.requiresDangerGestureConfirmation(gesture, on: .dock)
        )
    }

    private func showDangerGestureConfirmation(
        gesture: DockGestureKind,
        actionTitle: String,
        anchorPoint: CGPoint,
        source: PendingDangerGestureConfirmation.Source
    ) {
        clearDangerGestureConfirmation(dismissFeedback: false)

        // Confirmation is always the same gesture repeated, so the HUD shows the
        // triggering gesture glyph plus a "repeat to confirm" prompt naming the
        // action that is waiting.
        let confirmationGestureTitle = gesture.title(preferredLanguages: settingsStore.preferredLanguages)
        let confirmationText = String(
            format: settingsStore.localized("confirmation.repeat_gesture.format"),
            actionTitle
        )
        gestureFeedbackPresenter.show(
            gesture: gesture,
            gestureTitle: confirmationGestureTitle,
            actionTitle: confirmationText,
            anchor: anchorPoint,
            persistent: true,
            preview: nil
        )

        let timeout = UInt64(settingsStore.dangerGestureConfirmationDuration * 1_000_000_000)
        let timeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.clearDangerGestureConfirmation()
        }

        pendingDangerGestureConfirmation = PendingDangerGestureConfirmation(
            triggerGesture: gesture,
            confirmationGesture: gesture,
            source: source,
            anchorPoint: anchorPoint,
            timeoutTask: timeoutTask
        )
        syncEscMonitor()

        DebugLog.info(DebugLog.dock, "Showing danger gesture confirmation HUD")
    }

    private func clearDangerGestureConfirmation(dismissFeedback: Bool = true) {
        guard pendingDangerGestureConfirmation != nil else {
            return
        }

        pendingDangerGestureConfirmation?.timeoutTask?.cancel()
        pendingDangerGestureConfirmation = nil
        if dismissFeedback {
            gestureFeedbackPresenter.dismiss()
        }
        syncEscMonitor()
    }

    // Deprecated: once preview mode is fully removed, actions should no longer
    // need this release-time commit path.
    private func executePendingReleaseAction() {
        guard let pendingAction = releaseDeferredGestureState.takeAction() else { return }
        let action = pendingAction.action
        let releasedGesture = pendingAction.gesture
        gestureFeedbackPresenter.scheduleDismiss()

        switch action {
        case .dock(let dockAction, let application):
            guard let releasedGesture else {
                DebugLog.info(DebugLog.dock, "Ignoring deferred Dock action without a recorded gesture")
                break
            }
            guard !settingsStore.isGestureExcluded(releasedGesture, on: .dock, for: application) else {
                DebugLog.info(DebugLog.dock, "Ignoring deferred excluded Dock gesture \(releasedGesture.rawValue)")
                break
            }
            guard settingsStore.isDockGestureActionAvailable(dockAction) else {
                DebugLog.info(DebugLog.dock, "Ignoring deferred unavailable Dock action \(dockAction.rawValue)")
                break
            }
            endSmoothDockingSession(restore: false)
            DebugLog.info(DebugLog.dock, "Executing deferred dock action \(dockAction.rawValue) on finger release")
            scheduleDockGestureAction(dockAction, for: application, gesture: releasedGesture)
        case .titleBar(let windowAction, let event, let anchorPoint, let replacesWithTabClose):
            guard !settingsStore.isGestureExcluded(event.gesture, on: .titleBar, for: event.application) else {
                endSmoothDockingSession(restore: true)
                DebugLog.info(DebugLog.dock, "Ignoring deferred excluded title-bar gesture \(event.gesture.rawValue)")
                break
            }
            let allowsSmartFullScreenExit = settingsStore.smartPinchExitFullScreenEnabled && event.gesture == .pinchIn
            guard replacesWithTabClose || allowsSmartFullScreenExit || settingsStore.isWindowActionAvailable(windowAction) else {
                endSmoothDockingSession(restore: true)
                DebugLog.info(DebugLog.dock, "Ignoring deferred unavailable title-bar action \(String(describing: windowAction))")
                break
            }
            DebugLog.info(DebugLog.dock, "Executing deferred title-bar action \(String(describing: windowAction)) on finger release")
            if !commitSmoothDockingSessionIfNeeded(for: windowAction) {
                executeTitleBarAction(
                    windowAction,
                    event: event,
                    anchorPoint: anchorPoint,
                    replacesWithTabClose: replacesWithTabClose
                )
            }
        case .cornerDrag(let windowAction, let application, let anchorPoint, let source):
            let surface: GestureExclusionSurface = source == .dock ? .dock : .titleBar
            guard !settingsStore.isCornerDragExcluded(on: surface, for: application) else {
                endSmoothDockingSession(restore: true)
                DebugLog.info(DebugLog.dock, "Ignoring deferred excluded \(source.logLabel) corner drag")
                break
            }
            DebugLog.info(DebugLog.dock, "Executing deferred corner drag action \(String(describing: windowAction)) on finger release")
            if !commitSmoothDockingSessionIfNeeded(for: windowAction) {
                executeCornerDragAction(
                    windowAction,
                    application: application,
                    anchorPoint: anchorPoint,
                    source: source
                )
            }
        }

        // Clear any corner-drag session left over from the switch above so
        // hasActiveGestureState drops back to idle; otherwise the
        // activeCornerDrag* fields keep monitoring armed and the watchdog
        // ticking until the next touch sequence or the 30s timeout. This also
        // covers the corner-drag exclusion `break` path. For dock/title-bar
        // actions there is no active corner drag, so this is a harmless no-op.
        // Feedback dismissal was already scheduled at the top of this method.
        resetCornerDragSession(dismissFeedback: false)
        resetStandardRecognizers()
        syncEscMonitor()
    }

    private func executeCornerDragAction(
        _ action: WindowAction,
        application: InteractionTarget,
        anchorPoint: CGPoint,
        source: CornerDragSource
    ) {
        let surface: GestureExclusionSurface = source == .dock ? .dock : .titleBar
        guard !settingsStore.isCornerDragExcluded(on: surface, for: application) else {
            DebugLog.info(DebugLog.dock, "Ignoring excluded \(source.logLabel) corner drag action")
            return
        }

        runAsyncWindowAction(failureMessage: "Corner drag action failed") { [self] in
            try await windowManager.perform(
                action,
                on: application,
                layoutEngine: layoutEngine,
                preferredAppKitPoint: anchorPoint
            )
        }
    }

    private func computeReverseCancelThreshold() -> CGFloat {
        ReleaseDeferredGestureState.reverseCancelThreshold(
            sensitivity: settingsStore.reverseCancelSensitivity
        )
    }

    // Deprecated preview-mode helper: reverse cancellation only applies while a
    // release-deferred gesture is pending.
    private func checkReverseCancellation(frame: TrackpadTouchFrame) {
        guard settingsStore.reverseCancelEnabled else { return }
        if let gestureKind = releaseDeferredGestureState.reverseCancellationGesture(
            for: frame,
            threshold: computeReverseCancelThreshold()
        ) {
            DebugLog.info(DebugLog.dock, "Reverse movement detected for \(gestureKind.rawValue), cancelling pending action")
            cancelPendingReleaseAction()
        }
    }

    private func startOrUpdateSmoothDockingSession(
        for action: WindowAction,
        application: InteractionTarget,
        anchorPoint: CGPoint
    ) {
        guard action.supportsSmoothDocking else {
            endSmoothDockingSession(restore: true)
            return
        }

        if smoothDockingSession?.isFinished == true {
            smoothDockingSession = nil
            smoothDockingTarget = nil
        }
        // A session may be mid-teardown: it has begun its restore operation and
        // is awaiting the delayed finish task. Reclaim it only when it belongs
        // to the same target so a gesture on Window B never snaps Window A.
        if smoothDockingSession == nil,
           let reclaimed = finishingSmoothDockingSession,
           finishingSmoothDockingTarget == application {
            finishingSmoothDockingSession = nil
            finishingSmoothDockingTarget = nil
            if !reclaimed.isFinished {
                smoothDockingSession = reclaimed
                smoothDockingTarget = application
            }
        }

        if smoothDockingSession == nil {
            do {
                smoothDockingSession = try windowManager.beginSmoothDockingSession(
                    on: application,
                    preferredAppKitPoint: anchorPoint
                )
                smoothDockingTarget = application
            } catch let error as WindowManagerError {
                handleWindowManagerError(error)
                smoothDockingSession = nil
                smoothDockingTarget = nil
                return
            } catch {
                DebugLog.debug(DebugLog.dock, "Unable to begin smooth docking session: \(error.localizedDescription)")
                smoothDockingSession = nil
                smoothDockingTarget = nil
                return
            }
        }

        smoothDockingSession?.update(action: action)
    }

    private func restoreSmoothDockingSessionIfNeeded() {
        smoothDockingSession?.restore()
    }

    private func commitSmoothDockingSessionIfNeeded(for action: WindowAction) -> Bool {
        guard action.supportsSmoothDocking, let smoothDockingSession, !smoothDockingSession.isFinished else {
            endSmoothDockingSession(restore: false)
            return false
        }

        self.smoothDockingSession = nil
        self.smoothDockingTarget = nil
        applyTrackpadMonitoringState()
        runAsyncWindowAction(failureMessage: "Smooth docking commit failed") {
            defer { smoothDockingSession.finish() }
            _ = try await smoothDockingSession.commit()
        }
        return true
    }

    private func endSmoothDockingSession(restore: Bool) {
        guard let smoothDockingSession else {
            return
        }

        if restore {
            smoothDockingSession.restore()
            let session = smoothDockingSession
            let target = smoothDockingTarget
            // Move the session out of `smoothDockingSession` immediately so an
            // in-flight gesture update can't call `.update(...)` on a session
            // that is already restoring/ending during the delayed teardown.
            self.smoothDockingSession = nil
            self.smoothDockingTarget = nil
            finishingSmoothDockingSession = session
            finishingSmoothDockingTarget = target
            // The same session can be reclaimed and restored again while an
            // earlier confirmation is pending; identity alone cannot detect it.
            finishingSmoothDockingGeneration &+= 1
            let generation = finishingSmoothDockingGeneration
            applyTrackpadMonitoringState()
            Task { @MainActor [weak self] in
                guard let self,
                    self.finishingSmoothDockingGeneration == generation,
                    self.finishingSmoothDockingSession === session
                else {
                    return
                }

                do {
                    _ = try await session.commit()
                } catch is CancellationError {
                    // A reclaimed session belongs to the newer gesture.
                } catch {
                    DebugLog.debug(DebugLog.dock, "Smooth docking restore failed: \(error.localizedDescription)")
                }
                guard self.finishingSmoothDockingGeneration == generation,
                      self.finishingSmoothDockingSession === session
                else { return }
                session.finish()
                self.finishingSmoothDockingSession = nil
                self.finishingSmoothDockingTarget = nil
                self.applyTrackpadMonitoringState()
            }
            return
        }

        smoothDockingSession.finish()
        self.smoothDockingSession = nil
        self.smoothDockingTarget = nil
        applyTrackpadMonitoringState()
    }

    private func makeConfiguredRecognizer() -> DockGestureRecognizer {
        var recognizer = DockGestureRecognizer()
        configure(&recognizer)
        return recognizer
    }

    private func makeConfiguredCornerDragRecognizer() -> TitleBarCornerDragRecognizer {
        var recognizer = TitleBarCornerDragRecognizer()
        recognizer.holdDurationThreshold = settingsStore.titleBarCornerDragHoldDuration
        return recognizer
    }

    private func refreshRecognizerConfiguration() {
        configure(&dockRecognizer)
        dockCornerDragRecognizer.holdDurationThreshold = settingsStore.titleBarCornerDragHoldDuration
        configure(&titleBarRecognizer)
        titleBarCornerDragRecognizer.holdDurationThreshold = settingsStore.titleBarCornerDragHoldDuration
    }

    private func configure(_ recognizer: inout DockGestureRecognizer) {
        // sensitivity 0.0 → threshold 0.16 (hard), 1.0 → threshold 0.04 (easy)
        let swipeSens = settingsStore.swipeSensitivity
        recognizer.translationThreshold = CGFloat(0.16 - swipeSens * (0.16 - 0.04))
        // sensitivity 0.0 → threshold 0.14 (hard), 1.0 → threshold 0.03 (easy)
        let pinchSens = settingsStore.pinchSensitivity
        recognizer.pinchThreshold = CGFloat(0.14 - pinchSens * (0.14 - 0.03))
    }

#if DEBUG
    private func gestureStateDebugDescription() -> String {
        return "pendingAction=\(releaseDeferredGestureState.actionDebugDescription), pendingGesture=\(releaseDeferredGestureState.gestureKind?.rawValue ?? "nil"), dockSession=\(dockRecognizer.requiresHoveredApplication ? "idle" : "captured"), titleSession=\(titleBarRecognizer.requiresHoveredApplication ? "idle" : "captured"), dockCornerActive=\(dockCornerDragRecognizer.isActive), titleCornerActive=\(titleBarCornerDragRecognizer.isActive), activeCornerApp=\(activeCornerDragApplication?.logDescription ?? "nil")"
    }

    private func shouldLogFrame(
        touchCount: Int,
        dockHoveredApplication: InteractionTarget?,
        titleBarHoveredApplication: TitleBarHoverTarget?
    ) -> Bool {
        let hoveredApplicationLogValue = "dock=\(dockHoveredApplication?.logDescription ?? "nil")|title=\(titleBarHoveredApplication?.logDescription ?? "nil")"
        let now = Date()
        let shouldLog = touchCount != lastLoggedTouchCount ||
            hoveredApplicationLogValue != lastLoggedHover ||
            now.timeIntervalSince(lastFrameLogAt) >= 0.25

        if shouldLog {
            lastFrameLogAt = now
            lastLoggedTouchCount = touchCount
            lastLoggedHover = hoveredApplicationLogValue
        }

        return shouldLog
    }
#endif

    private func runAsyncWindowAction(
        failureMessage: String,
        _ action: @escaping @MainActor () async throws -> Void
    ) {
        Task { @MainActor [self] in
            do {
                try await action()
            } catch is CancellationError {
                return
            } catch let error as WindowManagerError {
                handleWindowManagerError(error)
            } catch {
                NSSound.beep()
                DebugLog.error(DebugLog.dock, "\(failureMessage): \(error.localizedDescription)")
            }
        }
    }

    private func requireWindowActionPerformed(_ didPerform: Bool) throws {
        guard didPerform else {
            throw WindowManagerError.unableToPerformAction
        }
    }

    private func handleWindowManagerError(_ error: WindowManagerError) {
        switch error {
        case .accessibilityPermissionMissing:
            guard !hasShownPermissionHint else { return }

            hasShownPermissionHint = true
            alertPresenter.show(
                title: settingsStore.localized("alert.permission_required.title"),
                message: settingsStore.localized("alert.permission_required.message")
            )
        default:
            DebugLog.error(DebugLog.dock, "Dock gesture action failed: \(error.localizedDescription)")
        }
    }
}
