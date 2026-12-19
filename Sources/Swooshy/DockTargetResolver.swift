import AppKit
import ApplicationServices
import Foundation

@MainActor
protocol DockTargetResolving: AnyObject {
    func clearCache()
    func currentDockTriggerRegions() -> [CGRect]
    func hoveredTarget(
        at appKitPoint: CGPoint,
        requireFrontmostOwnership: Bool
    ) -> InteractionTarget?
    func pressDockMinimizedItem(_ handle: DockMinimizedItemHandle) -> Bool
}

struct DockHoverCandidate: Equatable {
    let target: InteractionTarget
    let frame: CGRect
}

struct DockHoverSnapshot: Equatable {
    let candidates: [DockHoverCandidate]
    let bounds: CGRect

    init(candidates: [DockHoverCandidate]) {
        self.candidates = candidates
        self.bounds = candidates.reduce(CGRect.null) { $0.union($1.frame) }
    }

    func hoveredCandidate(at point: CGPoint) -> DockHoverCandidate? {
        candidates.first { $0.frame.contains(point) }
    }

    func containsApproximateDockRegion(_ point: CGPoint) -> Bool {
        !bounds.isNull && !bounds.isEmpty && bounds.contains(point)
    }
}

struct DockSnapshotCachePolicy: Equatable {
    let candidateTTL: TimeInterval
    let regionTTL: TimeInterval
    let preheatLeadTime: TimeInterval

    init(
        candidateTTL: TimeInterval = 0.25,
        regionTTL: TimeInterval = 1.0,
        preheatLeadTime: TimeInterval = 0.08
    ) {
        self.candidateTTL = candidateTTL
        self.regionTTL = regionTTL
        self.preheatLeadTime = min(preheatLeadTime, candidateTTL)
    }

    func shouldPreheat(now: Date, candidateExpiresAt: Date) -> Bool {
        now >= candidateExpiresAt.addingTimeInterval(-preheatLeadTime)
    }
}

@MainActor
protocol DockMinimizedWindowBindingManaging: AnyObject {
    func minimizedWindowSnapshotsEligibleForDockBinding() -> [WindowRecordSnapshot]
    func unboundMinimizedWindowSnapshots() -> [WindowRecordSnapshot]
    func bindDockMinimizedHandle(_ handle: DockMinimizedItemHandle, to windowIdentity: WindowIdentity)
    func unbindDockMinimizedHandle(_ handle: DockMinimizedItemHandle)
    func windowSnapshot(for identity: WindowIdentity) -> WindowRecordSnapshot?
}

@MainActor
final class MinimizedDockLedger {
    struct SnapshotItem {
        let token: DockElementToken
        let element: AXUIElement
        let frame: CGRect
        let title: String?

        init(
            token: DockElementToken,
            element: AXUIElement,
            frame: CGRect,
            title: String? = nil
        ) {
            self.token = token
            self.element = element
            self.frame = frame
            self.title = title
        }
    }

    private struct Entry {
        let handle: DockMinimizedItemHandle
        var token: DockElementToken
        var element: AXUIElement
        var frame: CGRect
        var title: String?
        var resolvedWindowIdentity: WindowIdentity?
    }

    private var entries: [Entry] = []

    func clear(registry: DockMinimizedWindowBindingManaging) {
        for entry in entries {
            registry.unbindDockMinimizedHandle(entry.handle)
        }
        entries = []
    }

    @discardableResult
    func reconcile(
        with items: [SnapshotItem],
        registry: DockMinimizedWindowBindingManaging
    ) -> [DockMinimizedItemHandle] {
        // Group previous entries by token in order so colliding CFHash fallback tokens
        // preserve distinct handles per item instead of dropping duplicates.
        var previousEntriesByToken: [DockElementToken: [Entry]] = [:]
        for entry in entries {
            previousEntriesByToken[entry.token, default: []].append(entry)
        }
        var nextEntries: [Entry] = []
        var reconciledHandles: [DockMinimizedItemHandle] = []
        reconciledHandles.reserveCapacity(items.count)

        for item in items {
            if var queue = previousEntriesByToken[item.token], !queue.isEmpty {
                var previousEntry = queue.removeFirst()
                previousEntriesByToken[item.token] = queue
                previousEntry.element = item.element
                previousEntry.frame = item.frame
                previousEntry.title = item.title
                if let existingIdentity = previousEntry.resolvedWindowIdentity {
                    if let snapshot = registry.windowSnapshot(for: existingIdentity), snapshot.isMinimized {
                        // Still validly bound to a minimized window.
                    } else {
                        registry.unbindDockMinimizedHandle(previousEntry.handle)
                        previousEntry.resolvedWindowIdentity = nil
                    }
                }
                nextEntries.append(previousEntry)
                reconciledHandles.append(previousEntry.handle)
                continue
            }

            let newEntry = Entry(
                handle: DockMinimizedItemHandle(),
                token: item.token,
                element: item.element,
                frame: item.frame,
                title: item.title,
                resolvedWindowIdentity: nil
            )
            nextEntries.append(newEntry)
            reconciledHandles.append(newEntry.handle)
        }

        let liveHandles = Set(nextEntries.map(\.handle))
        for previousEntry in entries where !liveHandles.contains(previousEntry.handle) {
            registry.unbindDockMinimizedHandle(previousEntry.handle)
        }

        var remainingObserved = registry.minimizedWindowSnapshotsEligibleForDockBinding()
        var remainingAllUnbound = registry.unboundMinimizedWindowSnapshots()

        // Pass 1: Bind unique title matches across all unresolved items first so
        // an earlier untitled/startup item cannot greedily steal a titled window.
        var unresolvedTitleCounts: [String: Int] = [:]
        for entry in nextEntries where entry.resolvedWindowIdentity == nil {
            let trimmedTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedTitle.isEmpty else { continue }
            unresolvedTitleCounts[trimmedTitle, default: 0] += 1
        }

        for index in nextEntries.indices where nextEntries[index].resolvedWindowIdentity == nil {
            let trimmedTitle = nextEntries[index].title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedTitle.isEmpty, unresolvedTitleCounts[trimmedTitle] == 1 else {
                continue
            }

            var combinedCandidates: [WindowRecordSnapshot] = []
            var seenIdentities: Set<WindowIdentity> = []
            for candidate in remainingAllUnbound + remainingObserved {
                if seenIdentities.insert(candidate.identity).inserted {
                    combinedCandidates.append(candidate)
                }
            }
            guard let matched = uniqueTitleMatch(for: trimmedTitle, in: combinedCandidates) else {
                continue
            }

            let handle = nextEntries[index].handle
            nextEntries[index].resolvedWindowIdentity = matched.identity
            registry.bindDockMinimizedHandle(handle, to: matched.identity)
            remainingObserved.removeAll { $0.identity == matched.identity }
            remainingAllUnbound.removeAll { $0.identity == matched.identity }
        }

        // Pass 2: Chronological fallback for remaining unresolved items using
        // observed minimized windows that were not claimed by title.
        for index in nextEntries.indices where nextEntries[index].resolvedWindowIdentity == nil {
            guard let matched = remainingObserved.first else {
                break
            }

            let handle = nextEntries[index].handle
            nextEntries[index].resolvedWindowIdentity = matched.identity
            registry.bindDockMinimizedHandle(handle, to: matched.identity)
            remainingObserved.removeAll { $0.identity == matched.identity }
            remainingAllUnbound.removeAll { $0.identity == matched.identity }
        }

        entries = nextEntries
        return reconciledHandles
    }

    private func uniqueTitleMatch(
        for trimmedTitle: String,
        in candidates: [WindowRecordSnapshot]
    ) -> WindowRecordSnapshot? {
        let exactMatches = candidates.filter { $0.title == trimmedTitle }
        if !exactMatches.isEmpty {
            return exactMatches.count == 1 ? exactMatches[0] : nil
        }

        let appNameMatches = candidates.filter {
            $0.title.isEmpty && $0.appIdentity.localizedName == trimmedTitle
        }
        if appNameMatches.count == 1 {
            return appNameMatches[0]
        }

        return nil
    }

    func target(
        for handle: DockMinimizedItemHandle,
        registry: DockMinimizedWindowBindingManaging
    ) -> InteractionTarget? {
        guard let entry = entries.first(where: { $0.handle == handle }) else {
            return nil
        }

        guard
            let windowIdentity = entry.resolvedWindowIdentity,
            let snapshot = registry.windowSnapshot(for: windowIdentity),
            snapshot.isMinimized
        else {
            return .unresolvedDockMinimizedItem(handle)
        }

        return .window(
            windowIdentity,
            app: snapshot.appIdentity,
            source: .dockMinimizedItem(handle)
        )
    }

    func handle(for token: DockElementToken) -> DockMinimizedItemHandle? {
        entries.first(where: { $0.token == token })?.handle
    }

    func press(_ handle: DockMinimizedItemHandle) -> Bool {
        guard let entry = entries.first(where: { $0.handle == handle }) else {
            return false
        }

        AXAttributeReader.configureMessagingTimeout(for: entry.element)
        return AXUIElementPerformAction(entry.element, kAXPressAction as CFString) == .success
    }
}

@MainActor
final class DockTargetResolver: DockTargetResolving {
    private let registry: WindowRegistry
    private let minimizedDockLedger = MinimizedDockLedger()
    private let cachePolicy = DockSnapshotCachePolicy()
    private let logTTL: TimeInterval = 0.4

    private struct CachedSnapshot {
        let snapshot: DockHoverSnapshot
        let candidateExpiresAt: Date
        let regionExpiresAt: Date
    }

    private struct CachedHoverHit {
        let target: InteractionTarget
        let frame: CGRect
        let expiresAt: Date
    }

    private struct DockAppSnapshotItem {
        let token: DockElementToken
        let frame: CGRect
        let identity: AppIdentity
    }

    private var appHandlesByToken: [DockElementToken: DockItemHandle] = [:]
    private var cachedSnapshot: CachedSnapshot?
    private var cachedHoverHit: CachedHoverHit?
    private var preheatTask: Task<Void, Never>?
#if DEBUG
    private var lastProbeLogAt = Date.distantPast
    private var lastProbeLogKey = ""
#endif

    init(registry: WindowRegistry) {
        self.registry = registry
    }

    func clearCache() {
        preheatTask?.cancel()
        preheatTask = nil
        cachedSnapshot = nil
        cachedHoverHit = nil
        appHandlesByToken = [:]
        minimizedDockLedger.clear(registry: registry)
#if DEBUG
        lastProbeLogAt = .distantPast
        lastProbeLogKey = ""
#endif
    }

    func currentDockTriggerRegions() -> [CGRect] {
        dockElementFrames()
    }

    func hoveredTarget(
        at appKitPoint: CGPoint,
        requireFrontmostOwnership: Bool
    ) -> InteractionTarget? {
        let now = Date()

        if
            let cachedHoverHit,
            now < cachedHoverHit.expiresAt,
            cachedHoverHit.frame.contains(appKitPoint),
            pointBelongsToDock(at: appKitPoint, required: requireFrontmostOwnership)
        {
            logProbeIfNeeded(
                key: "hit-cache:\(cachedHoverHit.target.logDescription):\(Int(appKitPoint.x)):\(Int(appKitPoint.y))",
                message: {
                    "Pointer hit cached Dock target \(cachedHoverHit.target.logDescription) at \(NSStringFromPoint(appKitPoint)); frame = \(NSStringFromRect(cachedHoverHit.frame))"
                }
            )
            return cachedHoverHit.target
        }

        let snapshot = dockSnapshot(containing: appKitPoint, at: now)
        guard snapshot.containsApproximateDockRegion(appKitPoint) else {
            cachedHoverHit = nil
            return nil
        }

        guard let hoveredCandidate = snapshot.hoveredCandidate(at: appKitPoint) else {
            cachedHoverHit = nil
            logMissIfNeeded(at: appKitPoint, snapshot: snapshot)
            return nil
        }

        guard pointBelongsToDock(at: appKitPoint, required: requireFrontmostOwnership) else {
            cachedHoverHit = nil
            return nil
        }

        cachedHoverHit = CachedHoverHit(
            target: hoveredCandidate.target,
            frame: hoveredCandidate.frame,
            expiresAt: now.addingTimeInterval(cachePolicy.candidateTTL)
        )
        logProbeIfNeeded(
            key: "hit:\(hoveredCandidate.target.logDescription):\(Int(appKitPoint.x)):\(Int(appKitPoint.y))",
            message: {
                "Pointer hit Dock target \(hoveredCandidate.target.logDescription) at \(NSStringFromPoint(appKitPoint)); frame = \(NSStringFromRect(hoveredCandidate.frame))"
            }
        )
        return hoveredCandidate.target
    }

    func pressDockMinimizedItem(_ handle: DockMinimizedItemHandle) -> Bool {
        minimizedDockLedger.press(handle)
    }

    private func pointBelongsToDock(at appKitPoint: CGPoint, required: Bool) -> Bool {
        guard required else {
            return true
        }

        guard
            let dockProcess = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.dock"
            ).first
        else {
            return false
        }

        guard let hitProcessIdentifier = AXAttributeReader.processIdentifier(at: appKitPoint) else {
            return false
        }

        return hitProcessIdentifier == dockProcess.processIdentifier
    }

    private func dockSnapshot(containing appKitPoint: CGPoint, at now: Date) -> DockHoverSnapshot {
        if let cachedSnapshot {
            if now < cachedSnapshot.candidateExpiresAt {
                if cachePolicy.shouldPreheat(now: now, candidateExpiresAt: cachedSnapshot.candidateExpiresAt) {
                    startPreheatIfNeeded()
                }
                return cachedSnapshot.snapshot
            }

            if
                now < cachedSnapshot.regionExpiresAt,
                !cachedSnapshot.snapshot.containsApproximateDockRegion(appKitPoint)
            {
                return cachedSnapshot.snapshot
            }
        }

        preheatTask?.cancel()
        preheatTask = nil
        let snapshot = rebuildDockSnapshot()
        cachedSnapshot = CachedSnapshot(
            snapshot: snapshot,
            candidateExpiresAt: now.addingTimeInterval(cachePolicy.candidateTTL),
            regionExpiresAt: now.addingTimeInterval(cachePolicy.regionTTL)
        )
        return snapshot
    }

    private func startPreheatIfNeeded() {
        guard preheatTask == nil else {
            return
        }

        preheatTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else {
                return
            }

            let snapshot = self.rebuildDockSnapshot()
            guard !Task.isCancelled else {
                return
            }

            let now = Date()
            self.cachedSnapshot = CachedSnapshot(
                snapshot: snapshot,
                candidateExpiresAt: now.addingTimeInterval(self.cachePolicy.candidateTTL),
                regionExpiresAt: now.addingTimeInterval(self.cachePolicy.regionTTL)
            )
            self.preheatTask = nil
        }
    }

    private func rebuildDockSnapshot() -> DockHoverSnapshot {
        guard let dockElements = readableDockElements() else {
            return cachedSnapshot?.snapshot ?? DockHoverSnapshot(candidates: [])
        }
        guard !dockElements.isEmpty else {
            return emptyDockSnapshot()
        }

        var appItems: [DockAppSnapshotItem] = []
        var minimizedItems: [MinimizedDockLedger.SnapshotItem] = []

        for dockElement in dockElements {
            let appKitFrame = dockElement.frame
            let token = DockElementToken(dockItemElement: dockElement.element)

            switch dockElement.subrole {
            case "AXApplicationDockItem":
                guard
                    let bundleURL = AXAttributeReader.url("AXURL" as CFString, from: dockElement.element),
                    let appIdentity = registry.appIdentity(forBundleURL: bundleURL)
                else {
                    continue
                }

                appItems.append(
                    DockAppSnapshotItem(
                        token: token,
                        frame: appKitFrame,
                        identity: appIdentity
                    )
                )
            case "AXMinimizedWindowDockItem":
                minimizedItems.append(
                    MinimizedDockLedger.SnapshotItem(
                        token: token,
                        element: dockElement.element,
                        frame: appKitFrame,
                        title: dockElement.title
                    )
                )
            default:
                continue
            }
        }

        let reconciledHandles = minimizedDockLedger.reconcile(with: minimizedItems, registry: registry)

        let liveAppTokens = Set(appItems.map(\.token))
        appHandlesByToken = appHandlesByToken.filter { liveAppTokens.contains($0.key) }

        var candidates: [DockHoverCandidate] = []
        for appItem in appItems {
            let handle = appHandlesByToken[appItem.token] ?? DockItemHandle()
            appHandlesByToken[appItem.token] = handle
            candidates.append(
                DockHoverCandidate(
                    target: .application(
                        appItem.identity,
                        source: .dockAppItem(handle)
                    ),
                    frame: appItem.frame
                )
            )
        }

        for (minimizedItem, handle) in zip(minimizedItems, reconciledHandles) {
            guard let target = minimizedDockLedger.target(for: handle, registry: registry) else {
                continue
            }

            candidates.append(
                DockHoverCandidate(
                    target: target,
                    frame: minimizedItem.frame
                )
            )
        }

        return DockHoverSnapshot(candidates: candidates)
    }

    private struct ReadableDockElement {
        let element: AXUIElement
        let subrole: String
        let frame: CGRect
        let title: String?
    }

    private func dockElementFrames() -> [CGRect] {
        readableDockElements()?.map(\.frame) ?? []
    }

    private func readableDockElements() -> [ReadableDockElement]? {
        guard AXIsProcessTrusted() else {
            return nil
        }

        guard let dockProcess = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return nil
        }

        let dockElement = AXAttributeReader.applicationElement(for: dockProcess.processIdentifier)
        guard case .success(let dockChildren) = AXAttributeReader.elementArray(kAXChildrenAttribute as CFString, from: dockElement) else {
            return nil
        }
        guard let dockList = dockChildren.first(where: {
            AXAttributeReader.string(kAXRoleAttribute as CFString, from: $0) == kAXListRole as String
        }) ?? dockChildren.first else {
            return []
        }

        guard case .success(let listChildren) = AXAttributeReader.elementArray(kAXChildrenAttribute as CFString, from: dockList) else {
            return nil
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return nil
        }
        let geometry = ScreenGeometry(screenFrames: screens.map(\.frame))
        return listChildren.compactMap { item in
            let subrole = AXAttributeReader.string(kAXSubroleAttribute as CFString, from: item) ?? ""
            guard subrole == "AXApplicationDockItem" || subrole == "AXMinimizedWindowDockItem" else {
                return nil
            }

            guard
                let axPosition = AXAttributeReader.point(kAXPositionAttribute as CFString, from: item),
                let axSize = AXAttributeReader.size(kAXSizeAttribute as CFString, from: item)
            else {
                return nil
            }

            let title = subrole == "AXMinimizedWindowDockItem"
                ? AXAttributeReader.string(kAXTitleAttribute as CFString, from: item)
                : nil

            return ReadableDockElement(
                element: item,
                subrole: subrole,
                frame: geometry.appKitFrame(
                    fromAXFrame: CGRect(origin: axPosition, size: axSize)
                ),
                title: title
            )
        }
    }

    private func emptyDockSnapshot() -> DockHoverSnapshot {
        minimizedDockLedger.clear(registry: registry)
        return DockHoverSnapshot(candidates: [])
    }

    private func logProbeIfNeeded(key: String, message: () -> String) {
#if DEBUG
        let now = Date()
        guard key != lastProbeLogKey || now.timeIntervalSince(lastProbeLogAt) >= logTTL else {
            return
        }

        lastProbeLogKey = key
        lastProbeLogAt = now
        DebugLog.debug(DebugLog.dock, message())
#endif
    }

    private func logMissIfNeeded(at appKitPoint: CGPoint, snapshot: DockHoverSnapshot) {
#if DEBUG
        var nearestCandidates: [(candidate: DockHoverCandidate, distance: CGFloat)] = []

        for candidate in snapshot.candidates {
            let distance = distanceFromPoint(appKitPoint, to: candidate.frame)
            let insertionIndex = nearestCandidates.firstIndex { distance < $0.distance } ?? nearestCandidates.endIndex
            nearestCandidates.insert((candidate, distance), at: insertionIndex)

            if nearestCandidates.count > 4 {
                nearestCandidates.removeLast()
            }
        }

        let nearestKey = nearestCandidates
            .map { "\($0.candidate.target.logDescription):\(Int($0.distance * 100))" }
            .joined(separator: ",")

        logProbeIfNeeded(
            key: "miss:\(nearestKey)",
            message: {
                let nearestSummary = nearestCandidates
                    .map {
                        "\($0.candidate.target.logDescription){frame=\(NSStringFromRect($0.candidate.frame)), distance=\(String(format: "%.2f", $0.distance))}"
                    }
                    .joined(separator: ", ")
                return "Pointer missed all Dock targets at \(NSStringFromPoint(appKitPoint)); evaluated \(snapshot.candidates.count) candidates; nearest = [\(nearestSummary)]"
            }
        )
#endif
    }

    private func distanceFromPoint(_ point: CGPoint, to frame: CGRect) -> CGFloat {
        if frame.contains(point) {
            return 0
        }

        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return sqrt((dx * dx) + (dy * dy))
    }
}
