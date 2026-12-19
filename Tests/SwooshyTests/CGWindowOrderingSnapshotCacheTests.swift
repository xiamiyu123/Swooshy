import CoreGraphics
import Foundation
import Testing
@testable import Swooshy

struct CGWindowOrderingSnapshotCacheTests {
    private func windowInfo(
        ownerProcessIdentifier: pid_t,
        windowIdentifier: CGWindowID,
        frame: CGRect
    ) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: NSNumber(value: ownerProcessIdentifier),
            kCGWindowNumber as String: NSNumber(value: windowIdentifier),
            kCGWindowBounds as String: [
                "X": frame.origin.x,
                "Y": frame.origin.y,
                "Width": frame.width,
                "Height": frame.height,
            ] as NSDictionary,
        ]
    }

    @MainActor
    @Test
    func reusesLoadedWindowInfoWithinTTL() {
        var loadCount = 0
        var currentDate = Date(timeIntervalSinceReferenceDate: 10)
        let cache = CGWindowOrderingSnapshotCache(
            ttl: 0.1,
            now: { currentDate },
            loadWindowInfoList: {
                loadCount += 1
                return [
                    windowInfo(
                        ownerProcessIdentifier: 42,
                        windowIdentifier: 701,
                        frame: CGRect(x: 0, y: 0, width: 800, height: 600)
                    ),
                    windowInfo(
                        ownerProcessIdentifier: 77,
                        windowIdentifier: 702,
                        frame: CGRect(x: 40, y: 40, width: 400, height: 300)
                    ),
                ]
            }
        )

        let first = cache.frontToBackWindowDescriptors(forOwnerProcessIdentifier: 42)
        let second = cache.frontToBackWindowDescriptors(forOwnerProcessIdentifier: 42)

        #expect(loadCount == 1)
        #expect(
            first == [
                WindowOrderDescriptor(
                    windowID: 701,
                    frame: CGRect(x: 0, y: 0, width: 800, height: 600)
                ),
            ]
        )
        #expect(second == first)

        currentDate = currentDate.addingTimeInterval(0.11)
        _ = cache.frontToBackWindowDescriptors(forOwnerProcessIdentifier: 42)

        #expect(loadCount == 2)
    }

    @MainActor
    @Test
    func reusesEmptySnapshotWithinTTL() {
        var loadCount = 0
        let cache = CGWindowOrderingSnapshotCache(
            ttl: 0.1,
            now: { Date(timeIntervalSinceReferenceDate: 20) },
            loadWindowInfoList: {
                loadCount += 1
                return nil
            }
        )

        #expect(cache.frontToBackWindowDescriptors(forOwnerProcessIdentifier: 42).isEmpty)
        #expect(cache.frontToBackWindowDescriptors(forOwnerProcessIdentifier: 42).isEmpty)
        #expect(loadCount == 1)
    }

    @MainActor
    @Test
    func topmostWindowRespectsOrderAndFiltersOverlaysAndExcludedPIDs() {
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        let floatingLayer = Int(CGWindowLevelForKey(.floatingWindow))
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let cache = CGWindowOrderingSnapshotCache(
            ttl: 0.1,
            now: { Date(timeIntervalSinceReferenceDate: 30) },
            loadWindowInfoList: {
                [
                    [
                        kCGWindowOwnerPID as String: NSNumber(value: 1),
                        kCGWindowNumber as String: NSNumber(value: 101),
                        kCGWindowLayer as String: NSNumber(value: statusLayer),
                        kCGWindowAlpha as String: NSNumber(value: 1.0),
                        kCGWindowBounds as String: frame.dictionaryRepresentation,
                    ],
                    [
                        kCGWindowOwnerPID as String: NSNumber(value: 5),
                        kCGWindowNumber as String: NSNumber(value: 105),
                        kCGWindowLayer as String: NSNumber(value: dockLayer),
                        kCGWindowAlpha as String: NSNumber(value: 1.0),
                        kCGWindowBounds as String: frame.dictionaryRepresentation,
                    ],
                    [
                        kCGWindowOwnerPID as String: NSNumber(value: 2),
                        kCGWindowNumber as String: NSNumber(value: 102),
                        kCGWindowLayer as String: NSNumber(value: 0),
                        kCGWindowAlpha as String: NSNumber(value: 0.0),
                        kCGWindowBounds as String: frame.dictionaryRepresentation,
                    ],
                    [
                        kCGWindowOwnerPID as String: NSNumber(value: 6),
                        kCGWindowNumber as String: NSNumber(value: 106),
                        kCGWindowLayer as String: NSNumber(value: floatingLayer),
                        kCGWindowAlpha as String: NSNumber(value: 1.0),
                        kCGWindowBounds as String: frame.dictionaryRepresentation,
                    ],
                    [
                        kCGWindowOwnerPID as String: NSNumber(value: 3),
                        kCGWindowNumber as String: NSNumber(value: 103),
                        kCGWindowLayer as String: NSNumber(value: 0),
                        kCGWindowAlpha as String: NSNumber(value: 1.0),
                        kCGWindowBounds as String: frame.dictionaryRepresentation,
                    ],
                    [
                        kCGWindowOwnerPID as String: NSNumber(value: 4),
                        kCGWindowNumber as String: NSNumber(value: 104),
                        kCGWindowLayer as String: NSNumber(value: 0),
                        kCGWindowAlpha as String: NSNumber(value: 1.0),
                        kCGWindowBounds as String: frame.dictionaryRepresentation,
                    ],
                ]
            }
        )

        #expect(cache.topmostWindow(atAXPoint: CGPoint(x: 100, y: 100))?.windowID == 106)
        #expect(
            cache.topmostWindow(
                atAXPoint: CGPoint(x: 100, y: 100),
                excludingProcessIdentifiers: [6]
            )?.windowID == 103
        )
        #expect(
            cache.topmostWindow(
                atAXPoint: CGPoint(x: 100, y: 100),
                excludingProcessIdentifiers: [6, 3]
            )?.windowID == 104
        )
        #expect(cache.topmostWindow(atAXPoint: CGPoint(x: 900, y: 900)) == nil)
    }
}
