import CoreGraphics
import Foundation

struct OnScreenWindowDescriptor: Equatable, Sendable {
    let ownerProcessIdentifier: pid_t
    let windowID: CGWindowID?
    let frame: CGRect
    let layer: Int
    let alpha: Double
}

@MainActor
final class CGWindowOrderingSnapshotCache {
    private struct CachedSnapshot {
        let descriptors: [CachedWindowDescriptor]
        let loadedAt: Date
    }

    private let ttl: TimeInterval
    private let now: () -> Date
    private let loadWindowInfoList: () -> [[String: Any]]?
    private var cachedSnapshot: CachedSnapshot?

    init(
        ttl: TimeInterval = 0.1,
        now: @escaping () -> Date = Date.init,
        loadWindowInfoList: @escaping () -> [[String: Any]]? = {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            return (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])?
                .filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != ownPID }
        }
    ) {
        self.ttl = ttl
        self.now = now
        self.loadWindowInfoList = loadWindowInfoList
    }

    func frontToBackWindowDescriptors(
        forOwnerProcessIdentifier processIdentifier: pid_t
    ) -> [WindowOrderDescriptor] {
        cachedDescriptors()
            .filter { $0.ownerProcessIdentifier == processIdentifier }
            .map { WindowOrderDescriptor(windowID: $0.windowID, frame: $0.frame) }
    }

    func onScreenWindows(
        excludingProcessIdentifiers: Set<pid_t> = []
    ) -> [OnScreenWindowDescriptor] {
        let maxLayer = Int(CGWindowLevelForKey(.dockWindow))
        return cachedDescriptors().compactMap { descriptor in
            guard
                descriptor.alpha > 0.01,
                descriptor.layer >= 0,
                descriptor.layer < maxLayer,
                !excludingProcessIdentifiers.contains(descriptor.ownerProcessIdentifier)
            else {
                return nil
            }
            return OnScreenWindowDescriptor(
                ownerProcessIdentifier: descriptor.ownerProcessIdentifier,
                windowID: descriptor.windowID,
                frame: descriptor.frame,
                layer: descriptor.layer,
                alpha: descriptor.alpha
            )
        }
    }

    func topmostWindow(
        atAXPoint axPoint: CGPoint,
        excludingProcessIdentifiers: Set<pid_t> = []
    ) -> OnScreenWindowDescriptor? {
        onScreenWindows(excludingProcessIdentifiers: excludingProcessIdentifiers).first {
            $0.frame.width >= 40 && $0.frame.height >= 20 && $0.frame.contains(axPoint)
        }
    }

    func reset() {
        cachedSnapshot = nil
    }

    private func cachedDescriptors() -> [CachedWindowDescriptor] {
        let currentDate = now()

        if
            let cachedSnapshot,
            currentDate.timeIntervalSince(cachedSnapshot.loadedAt) < ttl
        {
            return cachedSnapshot.descriptors
        }

        let descriptors = loadWindowInfoList().map(Self.makeDescriptors) ?? []
        cachedSnapshot = CachedSnapshot(
            descriptors: descriptors,
            loadedAt: currentDate
        )
        return descriptors
    }

    private static func makeDescriptors(from windowInfoList: [[String: Any]]) -> [CachedWindowDescriptor] {
        windowInfoList.compactMap(CachedWindowDescriptor.init)
    }
}

private struct CachedWindowDescriptor {
    let ownerProcessIdentifier: pid_t
    let windowID: CGWindowID?
    let frame: CGRect
    let layer: Int
    let alpha: Double

    init?(windowInfo: [String: Any]) {
        guard
            let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? NSNumber,
            let boundsDictionary = windowInfo[kCGWindowBounds as String] as? NSDictionary
        else {
            return nil
        }

        var frame = CGRect.null
        guard
            CGRectMakeWithDictionaryRepresentation(boundsDictionary, &frame),
            !frame.isNull,
            !frame.isEmpty
        else {
            return nil
        }

        ownerProcessIdentifier = ownerPID.int32Value
        windowID = (windowInfo[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        self.frame = frame.integral
        layer = (windowInfo[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        alpha = (windowInfo[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
    }
}
