import AppKit
import ApplicationServices
import Foundation

@MainActor
final class TitleBarAccessibilityProbe {
    struct AXHitTestTimeoutCooldown {
        let timeoutThreshold: TimeInterval
        let cooldownDuration: TimeInterval
        private var cooldownUntilByPID: [pid_t: Date] = [:]

        init(
            timeoutThreshold: TimeInterval = 0.25,
            cooldownDuration: TimeInterval = 1.0
        ) {
            self.timeoutThreshold = timeoutThreshold
            self.cooldownDuration = cooldownDuration
        }

        func isActive(for processIdentifier: pid_t, at now: Date) -> Bool {
            guard let until = cooldownUntilByPID[processIdentifier] else {
                return false
            }
            return now < until
        }

        mutating func recordSuccess(for processIdentifier: pid_t) {
            cooldownUntilByPID.removeValue(forKey: processIdentifier)
        }

        mutating func recordNilResult(
            for processIdentifier: pid_t,
            elapsed: TimeInterval,
            at now: Date
        ) {
            guard elapsed >= timeoutThreshold else {
                return
            }
            cooldownUntilByPID[processIdentifier] = now.addingTimeInterval(cooldownDuration)
        }

        mutating func reset() {
            cooldownUntilByPID.removeAll()
        }
    }

    private let registry: WindowRegistry
    private let windowOrderingSnapshotCache = CGWindowOrderingSnapshotCache(ttl: 0.05)
    private let cacheTTL: TimeInterval = 0.2
    private let negativeTabProbeTTL: TimeInterval = 0.2
    private let logTTL: TimeInterval = 0.4
    private var cachedHitRegion: CachedHitRegion?
    private var lastProbeLogAt = Date.distantPast
    private var lastProbeLogKey = ""
    private var preheatTask: Task<Void, Never>?
    private var preheatGeneration: UInt64 = 0
    private var negativeTabProbeCache: [NegativeTabProbeKey: Date] = [:]
    private var axHitTestTimeoutCooldown = AXHitTestTimeoutCooldown()
    nonisolated(unsafe) private var workspaceActivationObserver: NSObjectProtocol?

    private struct NegativeTabProbeKey: Hashable {
        let processIdentifier: pid_t
        let gridX: Int
        let gridY: Int
    }

    private struct CachedHitRegion {
        let application: InteractionTarget
        let processIdentifier: pid_t
        let frame: CGRect
        let titleBarHeight: CGFloat
        let isFullScreen: Bool
        let windowID: CGWindowID?
        let axWindowFrame: CGRect
        let expiresAt: Date
    }

    private struct HoveredWindowTarget {
        let application: InteractionTarget
        let processIdentifier: pid_t
        let window: AXUIElement
    }

    init(registry: WindowRegistry) {
        self.registry = registry
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clearCache()
            }
        }
    }

    deinit {
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver)
        }
    }

    func clearCache() {
        preheatGeneration &+= 1
        preheatTask?.cancel()
        preheatTask = nil
        cachedHitRegion = nil
        windowOrderingSnapshotCache.reset()
        registry.clearOrderingSnapshotCache()
        negativeTabProbeCache.removeAll()
        axHitTestTimeoutCooldown.reset()
        BrowserTabProbe.clearCache()
        lastProbeLogAt = .distantPast
        lastProbeLogKey = ""
    }

    func hoveredTarget(
        at appKitPoint: CGPoint,
        requireFrontmostOwnership: Bool,
        titleBarHeight: CGFloat,
        allowFullScreen: Bool = false,
        allowBrowserTabFallback: Bool = false
    ) -> TitleBarHoverTarget? {
        let now = Date()

        if let cachedHitRegion, now < cachedHitRegion.expiresAt {
            if cachedHitRegion.titleBarHeight != titleBarHeight || (cachedHitRegion.isFullScreen && !allowFullScreen) {
                self.cachedHitRegion = nil
            } else {
                if now >= cachedHitRegion.expiresAt.addingTimeInterval(-0.05) {
                    startPreheatIfNeeded(
                        titleBarHeight: titleBarHeight,
                        allowFullScreen: allowFullScreen,
                        requireFrontmostOwnership: requireFrontmostOwnership
                    )
                }

                if
                    cachedHitRegion.frame.contains(appKitPoint),
                    pointBelongsToFrontmostApplication(
                        appKitPoint,
                        processIdentifier: cachedHitRegion.processIdentifier,
                        windowID: cachedHitRegion.windowID,
                        axWindowFrame: cachedHitRegion.axWindowFrame,
                        required: requireFrontmostOwnership
                    )
                {
                    logProbeIfNeeded(
                        key: "hit-cache:\(cachedHitRegion.processIdentifier):\(Int(appKitPoint.x)):\(Int(appKitPoint.y))",
                        message: {
                            "Pointer hit cached title-bar region for \(cachedHitRegion.application.logDescription) at \(NSStringFromPoint(appKitPoint)); frame = \(NSStringFromRect(cachedHitRegion.frame))"
                        }
                    )
                    return TitleBarHoverTarget(
                        application: cachedHitRegion.application,
                        source: .titleBar
                    )
                }

                self.cachedHitRegion = nil
            }
        }

        guard AXIsProcessTrusted() else {
            cachedHitRegion = nil
            return nil
        }

        preheatGeneration &+= 1
        preheatTask?.cancel()
        preheatTask = nil

        if let registryHit = registry.titleBarHoverHit(
            at: appKitPoint,
            titleBarHeight: titleBarHeight,
            allowFullScreen: allowFullScreen,
            onScreenWindows: windowOrderingSnapshotCache.onScreenWindows()
        ) {
            if pointBelongsToFrontmostApplication(
                appKitPoint,
                processIdentifier: registryHit.processIdentifier,
                windowID: registryHit.windowID,
                axWindowFrame: registryHit.axWindowFrame,
                required: requireFrontmostOwnership
            ) {
                cachedHitRegion = CachedHitRegion(
                    application: registryHit.target.application,
                    processIdentifier: registryHit.processIdentifier,
                    frame: registryHit.frame,
                    titleBarHeight: titleBarHeight,
                    isFullScreen: registryHit.isFullScreen,
                    windowID: registryHit.windowID,
                    axWindowFrame: registryHit.axWindowFrame,
                    expiresAt: Date().addingTimeInterval(cacheTTL)
                )
                logProbeIfNeeded(
                    key: "hit-registry:\(registryHit.processIdentifier):\(Int(registryHit.frame.minX)):\(Int(registryHit.frame.minY)):\(Int(registryHit.frame.width)):\(Int(registryHit.frame.height))",
                    message: {
                        "Pointer hit registry title-bar region for \(registryHit.target.application.logDescription) at \(NSStringFromPoint(appKitPoint)); frame = \(NSStringFromRect(registryHit.frame))"
                    }
                )
                return registryHit.target
            }
        }

        guard let resolvedRegion = hitRegion(
            at: appKitPoint,
            titleBarHeight: titleBarHeight,
            allowFullScreen: allowFullScreen,
            requireFrontmostOwnership: requireFrontmostOwnership,
            expiresAt: { Date().addingTimeInterval(self.cacheTTL) }
        ) else {
            cachedHitRegion = nil
            return nil
        }

        let hitRegion = resolvedRegion.region
        let frameContainsPoint = hitRegion.frame.contains(appKitPoint)
        let shouldCheckTabFallback = allowBrowserTabFallback && !hitRegion.isFullScreen
        let ownsPoint: Bool
        if frameContainsPoint || shouldCheckTabFallback {
            ownsPoint = pointBelongsToFrontmostApplication(
                appKitPoint,
                processIdentifier: hitRegion.processIdentifier,
                windowID: hitRegion.windowID,
                axWindowFrame: hitRegion.axWindowFrame,
                required: requireFrontmostOwnership,
                precomputedHitTest: resolvedRegion.hitTestOutcome
            )
        } else {
            ownsPoint = false
        }

        if frameContainsPoint, ownsPoint {
            cachedHitRegion = hitRegion
            logProbeIfNeeded(
                key: "hit:\(hitRegion.processIdentifier):\(Int(hitRegion.frame.minX)):\(Int(hitRegion.frame.minY)):\(Int(hitRegion.frame.width)):\(Int(hitRegion.frame.height))",
                message: {
                    "Pointer hit title-bar region for \(hitRegion.application.logDescription) at \(NSStringFromPoint(appKitPoint)); frame = \(NSStringFromRect(hitRegion.frame))"
                }
            )
            return TitleBarHoverTarget(
                application: hitRegion.application.withSource(.titleBar),
                source: .titleBar
            )
        }

        cachedHitRegion = nil

        if
            allowBrowserTabFallback,
            !hitRegion.isFullScreen,
            ownsPoint,
            isBrowserTabWithNegativeCache(
                at: appKitPoint,
                processIdentifier: hitRegion.processIdentifier,
                now: now
            )
        {
            logProbeIfNeeded(
                key: "hit-browser-tab:\(hitRegion.processIdentifier):\(Int(appKitPoint.x)):\(Int(appKitPoint.y))",
                message: {
                    "Pointer hit browser-tab fallback region for \(hitRegion.application.logDescription) at \(NSStringFromPoint(appKitPoint))"
                }
            )
            return TitleBarHoverTarget(
                application: hitRegion.application.withSource(.browserTabFallback),
                source: .browserTabFallback
            )
        }

        logProbeIfNeeded(
            key: "miss:\(hitRegion.processIdentifier):\(Int(hitRegion.frame.minX)):\(Int(hitRegion.frame.minY)):\(Int(hitRegion.frame.width)):\(Int(hitRegion.frame.height))",
            message: {
                "Pointer missed title-bar region for \(hitRegion.application.logDescription) at \(NSStringFromPoint(appKitPoint)); frame = \(NSStringFromRect(hitRegion.frame))"
            }
        )
        return nil
    }

    private func isBrowserTabWithNegativeCache(
        at appKitPoint: CGPoint,
        processIdentifier: pid_t,
        now: Date
    ) -> Bool {
        let key = NegativeTabProbeKey(
            processIdentifier: processIdentifier,
            gridX: Int((appKitPoint.x / 4).rounded()),
            gridY: Int((appKitPoint.y / 4).rounded())
        )
        if let expiresAt = negativeTabProbeCache[key], now < expiresAt {
            return false
        }

        let isTab = BrowserTabProbe.isBrowserTab(
            at: appKitPoint,
            processIdentifier: processIdentifier
        )
        if !isTab {
            if negativeTabProbeCache.count > 64 {
                negativeTabProbeCache = negativeTabProbeCache.filter { now < $0.value }
            }
            negativeTabProbeCache[key] = now.addingTimeInterval(negativeTabProbeTTL)
        }
        return isTab
    }

    private func startPreheatIfNeeded(
        titleBarHeight: CGFloat,
        allowFullScreen: Bool,
        requireFrontmostOwnership: Bool
    ) {
        guard preheatTask == nil else {
            return
        }

        let generation = preheatGeneration
        preheatTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.preheatGeneration == generation else {
                return
            }

            let mouseLocation = NSEvent.mouseLocation

            guard !Task.isCancelled, self.preheatGeneration == generation else {
                return
            }

            guard AXIsProcessTrusted() else {
                self.cachedHitRegion = nil
                self.preheatTask = nil
                return
            }

            guard !Task.isCancelled, self.preheatGeneration == generation else {
                return
            }

            guard let hitRegion = self.hitRegion(
                at: mouseLocation,
                titleBarHeight: titleBarHeight,
                allowFullScreen: allowFullScreen,
                requireFrontmostOwnership: requireFrontmostOwnership,
                expiresAt: { Date().addingTimeInterval(self.cacheTTL) }
            )?.region else {
                guard !Task.isCancelled, self.preheatGeneration == generation else {
                    return
                }

                self.cachedHitRegion = nil
                self.preheatTask = nil
                return
            }

            guard
                !Task.isCancelled,
                self.preheatGeneration == generation,
                hitRegion.frame.contains(NSEvent.mouseLocation)
            else {
                if self.preheatGeneration == generation {
                    self.preheatTask = nil
                }
                return
            }

            self.cachedHitRegion = hitRegion
            self.preheatTask = nil
        }
    }

    private enum PrecomputedHitTestOutcome {
        case bypassedByCooldown
        case succeeded(processIdentifier: pid_t?)
        case nilResult
    }

    private struct ResolvedHitRegion {
        let region: CachedHitRegion
        let hitTestOutcome: PrecomputedHitTestOutcome
    }

    private struct ResolvedHoveredWindowTarget {
        let target: HoveredWindowTarget
        let hitTestOutcome: PrecomputedHitTestOutcome
    }

    private func hitRegion(
        at appKitPoint: CGPoint,
        titleBarHeight: CGFloat,
        allowFullScreen: Bool,
        requireFrontmostOwnership: Bool,
        expiresAt: () -> Date
    ) -> ResolvedHitRegion? {
        guard
            let resolvedHoveredTarget = hoveredWindowTarget(
                at: appKitPoint,
                requireFrontmostOwnership: requireFrontmostOwnership
            ),
            AXAttributeReader.string(kAXSubroleAttribute as CFString, from: resolvedHoveredTarget.target.window) != "AXUnknown",
            let axWindowFrame = axFrame(of: resolvedHoveredTarget.target.window)
        else {
            return nil
        }
        let hoveredTarget = resolvedHoveredTarget.target

        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let geometry = ScreenGeometry(screenFrames: screens.map(\.frame))
        let appKitWindowFrame = geometry.appKitFrame(fromAXFrame: axWindowFrame)
        guard appKitWindowFrame.width >= 120, appKitWindowFrame.height >= 80 else {
            return nil
        }

        let windowIsFullScreen = isFullScreen(hoveredTarget.window)
        if windowIsFullScreen, !allowFullScreen {
            return nil
        }

        let titleBarFrame = titleBarFrame(for: appKitWindowFrame, titleBarHeight: titleBarHeight)
        guard !titleBarFrame.isEmpty else {
            return nil
        }

        let windowID = AXAttributeReader.windowIdentifier(of: hoveredTarget.window)
        return ResolvedHitRegion(
            region: CachedHitRegion(
                application: hoveredTarget.application,
                processIdentifier: hoveredTarget.processIdentifier,
                frame: titleBarFrame,
                titleBarHeight: titleBarHeight,
                isFullScreen: windowIsFullScreen,
                windowID: windowID,
                axWindowFrame: axWindowFrame,
                expiresAt: expiresAt()
            ),
            hitTestOutcome: resolvedHoveredTarget.hitTestOutcome
        )
    }

    private func hoveredWindowTarget(
        at appKitPoint: CGPoint,
        requireFrontmostOwnership: Bool
    ) -> ResolvedHoveredWindowTarget? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let geometry = ScreenGeometry(screenFrames: screens.map(\.frame))
        let axPoint = geometry.axPoint(fromAppKitPoint: appKitPoint)
        let topmostCGWindow = windowOrderingSnapshotCache.topmostWindow(atAXPoint: axPoint)

        let hitElement: AXUIElement?
        let hitProcessIdentifier: pid_t?
        let hitTestOutcome: PrecomputedHitTestOutcome

        if let topmostCGWindow,
           axHitTestTimeoutCooldown.isActive(for: topmostCGWindow.ownerProcessIdentifier, at: Date())
        {
            hitElement = nil
            hitProcessIdentifier = nil
            hitTestOutcome = .bypassedByCooldown
        } else {
            let hitTestStartedAt = CFAbsoluteTimeGetCurrent()
            let probedElement = AXAttributeReader.hitElement(atAXPoint: axPoint)
            let probedPID = probedElement.flatMap(AXAttributeReader.processIdentifier(of:))
            hitElement = probedElement
            hitProcessIdentifier = probedPID
            if let probedPID {
                axHitTestTimeoutCooldown.recordSuccess(for: probedPID)
                hitTestOutcome = .succeeded(processIdentifier: probedPID)
            } else if probedElement != nil {
                hitTestOutcome = .succeeded(processIdentifier: nil)
            } else {
                let elapsed = CFAbsoluteTimeGetCurrent() - hitTestStartedAt
                if let topmostCGWindow {
                    axHitTestTimeoutCooldown.recordNilResult(
                        for: topmostCGWindow.ownerProcessIdentifier,
                        elapsed: elapsed,
                        at: Date()
                    )
                }
                hitTestOutcome = .nilResult
            }
        }

        let resolvedProcessIdentifier: pid_t
        let resolvedWindow: AXUIElement

        func resolveFallbackWindow(in appElement: AXUIElement) -> AXUIElement? {
            guard
                let window = focusedOrMainWindow(in: appElement),
                let frame = axFrame(of: window),
                frame.contains(axPoint)
            else {
                return nil
            }
            return window
        }

        if
            let topmostCGWindow,
            hitElement == nil || (requireFrontmostOwnership && hitProcessIdentifier != topmostCGWindow.ownerProcessIdentifier)
        {
            if requireFrontmostOwnership,
               let hitProcessIdentifier,
               hitProcessIdentifier != topmostCGWindow.ownerProcessIdentifier
            {
                return nil
            }
            resolvedProcessIdentifier = topmostCGWindow.ownerProcessIdentifier
            let appElement = AXAttributeReader.applicationElement(for: resolvedProcessIdentifier)
            if let matched = matchingWindow(for: topmostCGWindow, in: appElement) {
                resolvedWindow = matched
            } else if let fallback = resolveFallbackWindow(in: appElement) {
                resolvedWindow = fallback
            } else {
                return nil
            }
        } else {
            guard let hitElement, let hitProcessIdentifier else {
                return nil
            }

            resolvedProcessIdentifier = hitProcessIdentifier
            let appElement = AXAttributeReader.applicationElement(for: resolvedProcessIdentifier)
            if let directWindow = AXAttributeReader.window(containing: hitElement) {
                resolvedWindow = directWindow
            } else if
                let topmostCGWindow,
                topmostCGWindow.ownerProcessIdentifier == resolvedProcessIdentifier,
                let matched = matchingWindow(for: topmostCGWindow, in: appElement)
            {
                resolvedWindow = matched
            } else if let fallback = resolveFallbackWindow(in: appElement) {
                resolvedWindow = fallback
            } else {
                return nil
            }
        }

        guard
            let application = NSRunningApplication(processIdentifier: resolvedProcessIdentifier),
            !application.isTerminated,
            let appIdentity = registry.appIdentity(forProcessIdentifier: application.processIdentifier)
                ?? registry.ensureApplicationRegistered(processIdentifier: application.processIdentifier)
        else {
            return nil
        }

        let target: InteractionTarget
        if let windowIdentity = registry.windowIdentity(for: resolvedWindow, in: application) {
            target = .window(
                windowIdentity,
                app: appIdentity,
                source: .titleBar
            )
        } else {
            target = .application(appIdentity, source: .titleBar)
        }

        return ResolvedHoveredWindowTarget(
            target: HoveredWindowTarget(
                application: target,
                processIdentifier: application.processIdentifier,
                window: resolvedWindow
            ),
            hitTestOutcome: hitTestOutcome
        )
    }

    private func matchingWindow(
        for descriptor: OnScreenWindowDescriptor,
        in appElement: AXUIElement
    ) -> AXUIElement? {
        let windows = AXAttributeReader.elements(kAXWindowsAttribute as CFString, from: appElement)
        guard !windows.isEmpty else {
            return nil
        }

        if let descriptorWindowID = descriptor.windowID, descriptorWindowID != kCGNullWindowID {
            if let exactMatch = windows.first(where: {
                AXAttributeReader.windowIdentifier(of: $0) == descriptorWindowID
            }) {
                return exactMatch
            }
        }

        return windows.first { window in
            guard let frame = axFrame(of: window) else {
                return false
            }
            return Self.framesAreClose(frame, descriptor.frame, tolerance: 12)
        }
    }

    private func focusedOrMainWindow(in appElement: AXUIElement) -> AXUIElement? {
        AXAttributeReader.element(kAXFocusedWindowAttribute as CFString, from: appElement) ??
            AXAttributeReader.element(kAXMainWindowAttribute as CFString, from: appElement)
    }

    private func axFrame(of window: AXUIElement) -> CGRect? {
        guard
            let axPosition = AXAttributeReader.point(kAXPositionAttribute as CFString, from: window),
            let axSize = AXAttributeReader.size(kAXSizeAttribute as CFString, from: window)
        else {
            return nil
        }

        return CGRect(origin: axPosition, size: axSize).integral
    }

    private func titleBarFrame(for windowFrame: CGRect, titleBarHeight: CGFloat) -> CGRect {
        let height = SettingsStore.clampTitleBarTriggerHeight(Double(titleBarHeight))

        return CGRect(
            x: windowFrame.minX,
            y: windowFrame.maxY - CGFloat(height),
            width: windowFrame.width,
            height: CGFloat(height)
        ).integral
    }

    private func pointBelongsToFrontmostApplication(
        _ appKitPoint: CGPoint,
        processIdentifier: pid_t,
        windowID: CGWindowID?,
        axWindowFrame: CGRect,
        required: Bool,
        precomputedHitTest: PrecomputedHitTestOutcome? = nil
    ) -> Bool {
        guard required else {
            return true
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else { return false }
        let geometry = ScreenGeometry(screenFrames: screens.map(\.frame))
        let axPoint = geometry.axPoint(fromAppKitPoint: appKitPoint)
        let topmostCGWindow = windowOrderingSnapshotCache.topmostWindow(atAXPoint: axPoint)

        if let topmostCGWindow {
            guard topmostCGWindow.ownerProcessIdentifier == processIdentifier else {
                return false
            }

            if
                let windowID,
                windowID != kCGNullWindowID,
                let cgWindowID = topmostCGWindow.windowID,
                cgWindowID != kCGNullWindowID
            {
                guard windowID == cgWindowID else {
                    return false
                }
            } else if !axWindowFrame.isEmpty {
                guard Self.framesAreClose(axWindowFrame, topmostCGWindow.frame, tolerance: 12) else {
                    return false
                }
            }
        }

        if let precomputedHitTest {
            switch precomputedHitTest {
            case .bypassedByCooldown:
                return topmostCGWindow != nil
            case .succeeded(let hitProcessIdentifier):
                if let hitProcessIdentifier {
                    return hitProcessIdentifier == processIdentifier
                }
                return topmostCGWindow != nil
            case .nilResult:
                return topmostCGWindow != nil
            }
        }

        if topmostCGWindow != nil, axHitTestTimeoutCooldown.isActive(for: processIdentifier, at: Date()) {
            return true
        }

        let hitTestStartedAt = CFAbsoluteTimeGetCurrent()
        if let hitProcessIdentifier = AXAttributeReader.processIdentifier(at: appKitPoint) {
            axHitTestTimeoutCooldown.recordSuccess(for: processIdentifier)
            return hitProcessIdentifier == processIdentifier
        }

        let hitTestElapsed = CFAbsoluteTimeGetCurrent() - hitTestStartedAt
        if topmostCGWindow != nil {
            axHitTestTimeoutCooldown.recordNilResult(
                for: processIdentifier,
                elapsed: hitTestElapsed,
                at: Date()
            )
        }

        // Fail closed when AX hit-testing fails unless CGWindowList positively
        // confirmed the candidate window is visually topmost at this point.
        return topmostCGWindow != nil
    }

    private static func framesAreClose(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance &&
            abs(lhs.minY - rhs.minY) <= tolerance &&
            abs(lhs.width - rhs.width) <= tolerance &&
            abs(lhs.height - rhs.height) <= tolerance
    }

    private func isFullScreen(_ window: AXUIElement) -> Bool {
        AXAttributeReader.bool("AXFullScreen" as CFString, from: window) ?? false
    }

    private func logProbeIfNeeded(key: String, message: () -> String) {
        let now = Date()
        guard key != lastProbeLogKey || now.timeIntervalSince(lastProbeLogAt) >= logTTL else {
            return
        }

        lastProbeLogKey = key
        lastProbeLogAt = now
        DebugLog.debug(DebugLog.dock, message())
    }
}
