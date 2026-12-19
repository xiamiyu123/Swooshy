import CoreGraphics
import Foundation
import Testing
@testable import Swooshy

struct TitleBarHoverSnapshotTests {
    private let screenFrames = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]

    @Test
    func pointInsideTitleBarReturnsWindowTarget() throws {
        let windowIdentity = WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let snapshot = windowSnapshot(
            identity: windowIdentity,
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300)
        )

        let hit = try #require(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 485),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [snapshot],
            screenFrames: screenFrames
        ))

        #expect(hit.target.application == .window(windowIdentity, app: snapshot.appIdentity, source: .titleBar))
        #expect(hit.target.source == .titleBar)
        #expect(hit.frame == CGRect(x: 100, y: 460, width: 500, height: 40))
    }

    @Test
    func pointOutsideTitleBarDoesNotReturnTarget() {
        let snapshot = windowSnapshot(
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300)
        )

        #expect(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 440),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [snapshot],
            screenFrames: screenFrames
        ) == nil)

        #expect(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 20, y: 485),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [snapshot],
            screenFrames: screenFrames
        ) == nil)
    }

    @Test
    func minimizedWindowDoesNotReturnTarget() {
        let snapshot = windowSnapshot(
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300),
            isMinimized: true
        )

        #expect(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 485),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [snapshot],
            screenFrames: screenFrames
        ) == nil)
    }

    @Test
    func fullScreenWindowRequiresExplicitAllowance() throws {
        let snapshot = windowSnapshot(
            appKitFrame: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            isFullScreen: true
        )

        #expect(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 985),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [snapshot],
            screenFrames: screenFrames
        ) == nil)

        let hit = try #require(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 985),
            titleBarHeight: 40,
            allowFullScreen: true,
            snapshots: [snapshot],
            screenFrames: screenFrames
        ))
        #expect(hit.isFullScreen)
    }

    @Test
    func overlappingWindowsPreferFocusedThenMainThenStableOrdering() throws {
        let plain = windowSnapshot(
            identity: WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300)
        )
        let main = windowSnapshot(
            identity: WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!),
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300),
            isMain: true
        )
        let focused = windowSnapshot(
            identity: WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!),
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300),
            isFocused: true
        )

        let focusedHit = try #require(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 485),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [plain, main, focused],
            screenFrames: screenFrames
        ))
        #expect(focusedHit.target.application.windowIdentity == focused.identity)

        let mainHit = try #require(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 485),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [plain, main],
            screenFrames: screenFrames
        ))
        #expect(mainHit.target.application.windowIdentity == main.identity)

        let stableHit = try #require(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 120, y: 485),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [main.withFlags(isMain: false), plain],
            screenFrames: screenFrames
        ))
        #expect(stableHit.target.application.windowIdentity == plain.identity)
    }

    @Test
    func visibleWindowSnapshotsUseStableIdentityAsTieBreaker() {
        let earlierStableIdentity = WindowIdentity(
            rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let laterStableIdentity = WindowIdentity(
            rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        )
        let laterSnapshot = windowSnapshot(
            identity: laterStableIdentity,
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300)
        )
        let earlierSnapshot = windowSnapshot(
            identity: earlierStableIdentity,
            appKitFrame: CGRect(x: 100, y: 200, width: 500, height: 300)
        )

        let ordered = WindowRegistry.visibleWindowSnapshotsInStableOrder([
            laterSnapshot,
            earlierSnapshot,
        ])

        #expect(ordered.map(\.identity) == [earlierStableIdentity, laterStableIdentity])
    }

    @Test
    func occludedLowerWindowIsRejectedWhenAnotherWindowIsVisuallyOnTop() {
        let lowerAppKitFrame = CGRect(x: 0, y: 100, width: 1000, height: 700)
        let lowerSnapshot = windowSnapshot(
            identity: WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000021")!),
            appKitFrame: lowerAppKitFrame,
            isFocused: true,
            isMain: true,
            processIdentifier: 100,
            windowID: 501
        )
        let frontAXFrame = axFrame(from: CGRect(x: 100, y: 200, width: 800, height: 700))
        let onScreenWindows = [
            OnScreenWindowDescriptor(
                ownerProcessIdentifier: 999,
                windowID: 901,
                frame: frontAXFrame,
                layer: 0,
                alpha: 1.0
            ),
            OnScreenWindowDescriptor(
                ownerProcessIdentifier: 100,
                windowID: 501,
                frame: axFrame(from: lowerAppKitFrame),
                layer: 0,
                alpha: 1.0
            ),
        ]

        // Pointer sits over lowerSnapshot's title bar, which is covered by pid 999's body.
        #expect(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 300, y: 785),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [lowerSnapshot],
            screenFrames: screenFrames,
            onScreenWindows: onScreenWindows
        ) == nil)
    }

    @Test
    func sameAppOverlappingWindowsPreferVisuallyTopmostWindow() throws {
        let lowerID = WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000031")!)
        let upperID = WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000032")!)
        let sharedFrame = CGRect(x: 100, y: 200, width: 500, height: 300)
        let lower = windowSnapshot(
            identity: lowerID,
            appKitFrame: sharedFrame,
            isFocused: true,
            isMain: true,
            processIdentifier: 100,
            windowID: 10
        )
        let upper = windowSnapshot(
            identity: upperID,
            appKitFrame: sharedFrame,
            processIdentifier: 100,
            windowID: 20
        )
        let onScreenWindows = [
            OnScreenWindowDescriptor(
                ownerProcessIdentifier: 100,
                windowID: 20,
                frame: axFrame(from: sharedFrame),
                layer: 0,
                alpha: 1.0
            ),
            OnScreenWindowDescriptor(
                ownerProcessIdentifier: 100,
                windowID: 10,
                frame: axFrame(from: sharedFrame),
                layer: 0,
                alpha: 1.0
            ),
        ]

        let hit = try #require(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 150, y: 485),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [lower, upper],
            screenFrames: screenFrames,
            onScreenWindows: onScreenWindows
        ))
        #expect(hit.target.application.windowIdentity == upperID)
        #expect(hit.windowID == 20)
    }

    @Test
    func unknownSubroleGhostWindowIsIgnored() {
        let ghost = windowSnapshot(
            appKitFrame: CGRect(x: 0, y: 100, width: 1000, height: 700),
            isFocused: true,
            isMain: true,
            subrole: "AXUnknown"
        )

        #expect(WindowRegistry.titleBarHoverHit(
            at: CGPoint(x: 300, y: 785),
            titleBarHeight: 40,
            allowFullScreen: false,
            snapshots: [ghost],
            screenFrames: screenFrames
        ) == nil)
    }

    @MainActor
    @Test
    func axTimeoutAbortThresholdTriggersAtAndAboveBoundary() {
        #expect(!WindowManager.shouldAbortLookupAfterAXTimeout(elapsed: 0.1))
        #expect(!WindowManager.shouldAbortLookupAfterAXTimeout(elapsed: 0.249))
        #expect(WindowManager.shouldAbortLookupAfterAXTimeout(elapsed: 0.25))
        #expect(WindowManager.shouldAbortLookupAfterAXTimeout(elapsed: 0.35))
    }

    @MainActor
    @Test
    func axHitTestTimeoutCooldownIsPerPIDAndExpires() {
        var cooldown = TitleBarAccessibilityProbe.AXHitTestTimeoutCooldown(
            timeoutThreshold: 0.25,
            cooldownDuration: 1.0
        )
        let start = Date(timeIntervalSince1970: 1_000)

        // Fast nil does not activate cooldown.
        cooldown.recordNilResult(for: 100, elapsed: 0.05, at: start)
        #expect(!cooldown.isActive(for: 100, at: start))

        // Slow nil activates 1.0s cooldown only for that PID.
        cooldown.recordNilResult(for: 100, elapsed: 0.25, at: start)
        #expect(cooldown.isActive(for: 100, at: start.addingTimeInterval(0.5)))
        #expect(!cooldown.isActive(for: 200, at: start.addingTimeInterval(0.5)))

        // Expires after cooldown duration.
        #expect(!cooldown.isActive(for: 100, at: start.addingTimeInterval(1.0)))

        // Success clears active cooldown immediately.
        cooldown.recordNilResult(for: 100, elapsed: 0.35, at: start)
        #expect(cooldown.isActive(for: 100, at: start.addingTimeInterval(0.1)))
        cooldown.recordSuccess(for: 100)
        #expect(!cooldown.isActive(for: 100, at: start.addingTimeInterval(0.1)))

        // Reset clears all cooldowns.
        cooldown.recordNilResult(for: 100, elapsed: 0.35, at: start)
        cooldown.recordNilResult(for: 200, elapsed: 0.35, at: start)
        cooldown.reset()
        #expect(!cooldown.isActive(for: 100, at: start.addingTimeInterval(0.1)))
        #expect(!cooldown.isActive(for: 200, at: start.addingTimeInterval(0.1)))
    }

    private func windowSnapshot(
        identity: WindowIdentity = WindowIdentity(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!),
        appKitFrame: CGRect,
        isMinimized: Bool = false,
        isFocused: Bool = false,
        isMain: Bool = false,
        isFullScreen: Bool = false,
        processIdentifier: pid_t = 100,
        subrole: String? = nil,
        windowID: CGWindowID? = nil
    ) -> WindowRecordSnapshot {
        WindowRecordSnapshot(
            identity: identity,
            appIdentity: appIdentity(processIdentifier: processIdentifier),
            ownerProcessIdentifier: processIdentifier,
            title: "Window",
            frame: axFrame(from: appKitFrame),
            isMinimized: isMinimized,
            isFocused: isFocused,
            isMain: isMain,
            isFullScreen: isFullScreen,
            lastMinimizedAt: nil,
            boundDockMinimizedHandle: nil,
            subrole: subrole,
            windowID: windowID
        )
    }

    private func appIdentity(processIdentifier: pid_t) -> AppIdentity {
        AppIdentity(
            bundleURL: URL(fileURLWithPath: "/Applications/Test.app"),
            bundleIdentifier: "com.example.test",
            processIdentifier: processIdentifier,
            localizedName: "Test"
        )!
    }

    private func axFrame(from appKitFrame: CGRect) -> CGRect {
        ScreenGeometry(screenFrames: screenFrames).axFrame(fromAppKitFrame: appKitFrame)
    }
}

private extension WindowRecordSnapshot {
    func withFlags(isMain: Bool) -> WindowRecordSnapshot {
        WindowRecordSnapshot(
            identity: identity,
            appIdentity: appIdentity,
            ownerProcessIdentifier: ownerProcessIdentifier,
            title: title,
            frame: frame,
            isMinimized: isMinimized,
            isFocused: isFocused,
            isMain: isMain,
            isFullScreen: isFullScreen,
            lastMinimizedAt: lastMinimizedAt,
            boundDockMinimizedHandle: boundDockMinimizedHandle
        )
    }
}
